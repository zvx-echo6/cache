//! BlueZ signals for the selected adapter, and the local advertisement's Release callback.

use std::pin::Pin;
use std::time::{Duration, Instant};

use bluer::Uuid;
use dbus::arg::PropMap;
use dbus::channel::MatchingReceiver;
use dbus::nonblock::Proxy;
use dbus::{Error, Message, Path};
use dbus_crossroads::Crossroads;
use futures_util::{Stream, StreamExt};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

const DBUS: &str = "org.freedesktop.DBus";
const BLUEZ: &str = "org.bluez";
const ADAPTER: &str = "org.bluez.Adapter1";
const ADV_MANAGER: &str = "org.bluez.LEAdvertisingManager1";
const GATT_MANAGER: &str = "org.bluez.GattManager1";
const ADV_PATH: &str = "/org/prns/advertisement";
const CALL_TIMEOUT: Duration = Duration::from_secs(5);

pub(super) const ADVERTISING_INTERVAL_MIN_MS: u32 = 100;
pub(super) const ADVERTISING_INTERVAL_MAX_MS: u32 = 150;

#[derive(Debug, Eq, PartialEq)]
pub(super) enum BluezEvent {
    OwnerLost,
    AdapterRemoved,
    AdvertisingManagerRemoved,
    GattManagerRemoved,
}

fn owner_lost(owner: &str, name: &str, old_owner: &str, new_owner: &str) -> bool {
    name == BLUEZ && old_owner == owner && old_owner != new_owner
}

fn adapter_removals(adapter: &str, path: &str, interfaces: &[String]) -> Vec<BluezEvent> {
    if adapter != path {
        return Vec::new();
    }
    if interfaces.iter().any(|name| name == ADAPTER) {
        return vec![BluezEvent::AdapterRemoved];
    }
    interfaces.iter().filter_map(|name| match name.as_str() {
        ADV_MANAGER => Some(BluezEvent::AdvertisingManagerRemoved),
        GATT_MANAGER => Some(BluezEvent::GattManagerRemoved),
        _ => None,
    }).collect()
}

pub(super) struct BluezWatch {
    pub owner: String,
    pub adapter_path: String,
    pub events: Option<Pin<Box<dyn Stream<Item = BluezEvent> + Send>>>,
    pub retry_at: Option<Instant>,
}

impl BluezWatch {
    pub async fn open(adapter_name: &str) -> Result<Self, Error> {
        let (mut io, connection) = dbus_tokio::connection::new_system_sync()?;
        let adapter_path = format!("/org/bluez/{adapter_name}");
        let owner_rule = dbus::message::MatchRule::new_signal(DBUS, "NameOwnerChanged")
            .with_sender(DBUS)
            .with_path("/org/freedesktop/DBus");
        let setup = async {
            let losses = connection.add_match(owner_rule).await?.stream::<(String, String, String)>();
            let bus = Proxy::new(DBUS, "/org/freedesktop/DBus", CALL_TIMEOUT, connection.as_ref());
            let (owner,): (String,) = bus.method_call(DBUS, "GetNameOwner", (BLUEZ,)).await?;
            let removal_rule = dbus::message::MatchRule::new_signal(
                "org.freedesktop.DBus.ObjectManager",
                "InterfacesRemoved",
            )
            .with_sender(owner.clone())
            .with_path("/");
            let removals = connection.add_match(removal_rule).await?.stream::<(Path<'static>, Vec<String>)>();
            Ok::<_, Error>((owner, losses, removals))
        };
        let (owner, (owner_match, losses), (removal_match, removals)) = tokio::select! {
            result = setup => result?,
            error = &mut io => return Err(Error::new_failed(&error.to_string())),
        };
        let watched_owner = owner.clone();
        let losses = losses.filter_map(move |(_, (name, old, new))| {
            let _keep_match = &owner_match;
            std::future::ready(owner_lost(&watched_owner, &name, &old, &new).then_some(BluezEvent::OwnerLost))
        });
        let watched_path = adapter_path.clone();
        let removals = removals.flat_map(move |(_, (path, interfaces))| {
            let _keep_match = &removal_match;
            futures_util::stream::iter(adapter_removals(&watched_path, &path, &interfaces))
        });
        Ok(Self {
            owner,
            adapter_path,
            events: Some(Box::pin(futures_util::stream::select(losses, removals).take_until(io))),
            retry_at: None,
        })
    }

    pub fn interrupted(&mut self, now: Instant) {
        self.events = None;
        self.retry_at = Some(now);
    }

    pub fn restore(&mut self, replacement: Result<Self, Error>, now: Instant) -> Result<(), &'static str> {
        match replacement {
            Ok(watch) if watch.owner == self.owner => *self = watch,
            Ok(_) => return Err("org.bluez changed owner while monitoring was interrupted"),
            Err(error) if error.name() == Some("org.freedesktop.DBus.Error.NameHasNoOwner") => {
                return Err("org.bluez left the system bus");
            }
            Err(error) => {
                crate::diagnostic_log::warn!("bluetooth: could not restore BlueZ watch: {error}");
                self.retry_at = Some(now + super::CONTROL_PLANE_RETRY_INTERVAL);
            }
        }
        Ok(())
    }
}

/// Whether introspection XML lists `method` on `interface`. BlueZ hides its
/// experimental methods (such as `Adapter1.ConnectDevice`) unless bluetoothd
/// runs with experimental features enabled.
fn introspection_has_method(xml: &str, interface: &str, method: &str) -> bool {
    let Some(start) = xml.find(&format!("<interface name=\"{interface}\"")) else {
        return false;
    };
    let section = &xml[start..];
    let section = section.find("</interface>").map_or(section, |end| &section[..end]);
    section.contains(&format!("<method name=\"{method}\""))
}

/// Asks BlueZ whether the adapter object exposes `Adapter1.ConnectDevice`.
pub(super) async fn adapter_has_connect_device(adapter_name: &str) -> bool {
    let Ok((io, connection)) = dbus_tokio::connection::new_system_sync() else {
        return false;
    };
    let io = tokio::spawn(async move {
        let _ = io.await;
    });
    let path = format!("/org/bluez/{adapter_name}");
    let proxy = Proxy::new(BLUEZ, path, CALL_TIMEOUT, connection.as_ref());
    let reply: Result<(String,), Error> =
        proxy.method_call("org.freedesktop.DBus.Introspectable", "Introspect", ()).await;
    io.abort();
    reply.is_ok_and(|(xml,)| introspection_has_method(&xml, ADAPTER, "ConnectDevice"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const STOCK_ADAPTER_XML: &str = r#"<node>
  <interface name="org.freedesktop.DBus.Introspectable"><method name="Introspect"/></interface>
  <interface name="org.bluez.Adapter1">
    <method name="StartDiscovery"/>
    <method name="RemoveDevice"><arg name="device" type="o" direction="in"/></method>
  </interface>
  <interface name="org.bluez.GattManager1"><method name="ConnectDevice"/></interface>
</node>"#;

    #[test]
    fn connect_device_is_detected_only_on_the_adapter_interface() {
        assert!(!introspection_has_method(STOCK_ADAPTER_XML, ADAPTER, "ConnectDevice"));
        let experimental = STOCK_ADAPTER_XML.replace(
            "<method name=\"StartDiscovery\"/>",
            "<method name=\"StartDiscovery\"/><method name=\"ConnectDevice\"><arg name=\"properties\" type=\"a{sv}\"/></method>",
        );
        assert!(introspection_has_method(&experimental, ADAPTER, "ConnectDevice"));
        assert!(!introspection_has_method("<node/>", ADAPTER, "ConnectDevice"));
    }

    #[test]
    fn owner_loss_only_matches_the_daemon_this_session_opened_with() {
        assert!(owner_lost(":1.4", BLUEZ, ":1.4", ""));
        assert!(owner_lost(":1.4", BLUEZ, ":1.4", ":1.5"));
        assert!(!owner_lost(":1.4", BLUEZ, "", ":1.4"));
        assert!(!owner_lost(":1.4", BLUEZ, ":1.2", ":1.4"));
        assert!(!owner_lost(":1.4", "org.bluez.other", ":1.4", ""));
    }

    #[test]
    fn manager_removals_are_independent_until_the_selected_adapter_is_gone() {
        const PATH: &str = "/org/bluez/hci0";
        let managers = [ADV_MANAGER.to_owned(), GATT_MANAGER.to_owned()];
        assert!(adapter_removals(PATH, "/org/bluez/hci1", &managers).is_empty());
        assert_eq!(
            adapter_removals(PATH, PATH, &managers),
            [BluezEvent::AdvertisingManagerRemoved, BluezEvent::GattManagerRemoved],
        );
        assert_eq!(
            adapter_removals(PATH, PATH, &[ADV_MANAGER.to_owned(), ADAPTER.to_owned()]),
            [BluezEvent::AdapterRemoved],
        );
    }

    #[test]
    fn an_interrupted_watch_retries_and_restores_only_the_same_owner() {
        fn watch(owner: &str) -> BluezWatch {
            BluezWatch {
                owner: owner.into(),
                adapter_path: "/org/bluez/hci0".into(),
                events: Some(Box::pin(futures_util::stream::pending())),
                retry_at: None,
            }
        }

        let now = Instant::now();
        let mut original = watch(":1.4");
        original.interrupted(now);
        assert!(original.events.is_none());
        assert_eq!(original.retry_at, Some(now));
        original.restore(Err(Error::new_failed("watch disconnected")), now)
            .expect("a watch failure is recoverable");
        let retry = now + super::super::CONTROL_PLANE_RETRY_INTERVAL;
        assert_eq!(original.retry_at, Some(retry));
        original.restore(Ok(watch(":1.4")), retry).expect("same owner");
        assert!(original.events.is_some());
        assert_eq!(original.retry_at, None);

        original.interrupted(retry);
        assert_eq!(
            original.restore(Ok(watch(":1.5")), retry),
            Err("org.bluez changed owner while monitoring was interrupted"),
        );
        assert_eq!(
            original.restore(Err(Error::new_custom("org.freedesktop.DBus.Error.NameHasNoOwner", "gone")), retry),
            Err("org.bluez left the system bus"),
        );
        assert!(original.events.is_none());
    }

    #[test]
    fn only_bluez_can_release_the_advertisement() {
        struct ReplySink;
        impl dbus::channel::Sender for ReplySink {
            fn send(&self, _: Message) -> Result<u32, ()> { Ok(1) }
        }

        let (release, mut released) = oneshot::channel();
        let mut objects = advertisement_objects(Uuid::nil(), ":1.4".into(), release);
        let mut call = |sender: Option<&str>| {
            let mut message = Message::new_method_call(BLUEZ, ADV_PATH, "org.bluez.LEAdvertisement1", "Release")
                .expect("valid Release message");
            let sender = sender.map(|sender| dbus::strings::BusName::new(sender).expect("valid sender"));
            message.set_sender(sender);
            message.set_serial(1);
            objects.handle_message(message, &ReplySink).expect("Release dispatch");
        };
        call(Some(":1.5"));
        call(None);
        assert_eq!(released.try_recv(), Err(oneshot::error::TryRecvError::Empty));
        call(Some(":1.4"));
        assert_eq!(released.try_recv(), Ok(()));
    }
}

fn advertisement_objects(uuid: Uuid, owner: String, release: oneshot::Sender<()>) -> Crossroads {
    let mut objects = Crossroads::new();
    let token = objects.register("org.bluez.LEAdvertisement1", |interface| {
        interface.method("Release", (), (), move |context, release: &mut Option<oneshot::Sender<()>>, ()| {
            if context.message().sender().is_some_and(|sender| &*sender == owner.as_str()) {
                if let Some(release) = release.take() {
                    let _ = release.send(());
                }
            }
            Ok(())
        });
        interface.property::<String, _>("Type").get(|_, _| Ok("peripheral".to_owned()));
        interface.property::<Vec<String>, _>("ServiceUUIDs").get(move |_, _| Ok(vec![uuid.to_string()]));
        interface.property::<std::collections::HashMap<u16, dbus::arg::Variant<Vec<u8>>>, _>("ManufacturerData")
            .get(|_, _| Ok([(0xffff, dbus::arg::Variant(vec![0x03, 0x00]))].into_iter().collect()));
        interface.property::<bool, _>("Discoverable").get(|_, _| Ok(true));
        interface.property::<u32, _>("MinInterval").get(|_, _| Ok(ADVERTISING_INTERVAL_MIN_MS));
        interface.property::<u32, _>("MaxInterval").get(|_, _| Ok(ADVERTISING_INTERVAL_MAX_MS));
    });
    objects.insert(ADV_PATH, &[token], Some(release));
    objects
}

/// Each registration owns its bus connection. Closing it releases that registration in BlueZ,
/// including when the supervisor is cancelled during RegisterAdvertisement.
pub(super) struct AdvertisementHandle {
    io: JoinHandle<()>,
    pub released: oneshot::Receiver<()>,
    reason: &'static str,
}

impl AdvertisementHandle {
    pub async fn register(
        watch: &BluezWatch,
        uuid: Uuid,
        reason: &'static str,
    ) -> Result<Self, Error> {
        let (io, connection) = dbus_tokio::connection::new_system_sync()?;
        let (release, released) = oneshot::channel();
        let mut objects = advertisement_objects(uuid, watch.owner.clone(), release);
        connection.start_receive(
            dbus::message::MatchRule::new_method_call(),
            Box::new(move |message: Message, connection| {
                let _ = objects.handle_message(message, connection);
                true
            }),
        );
        let io = tokio::spawn(async move {
            let error = io.await;
            crate::diagnostic_log::warn!("bluetooth: advertisement D-Bus connection ended: {error}");
        });
        let mut handle = Self { io, released, reason: "registration cancelled" };
        let proxy = Proxy::new(watch.owner.as_str(), watch.adapter_path.as_str(), CALL_TIMEOUT, connection.as_ref());
        super::log_adapter_action("register advertisement", reason);
        let registered: Result<(), Error> = proxy.method_call(
            ADV_MANAGER,
            "RegisterAdvertisement",
            (Path::from(ADV_PATH), PropMap::new()),
        ).await;
        if registered.is_err() {
            handle.reason = "registration failed";
        }
        registered?;
        handle.reason = "Bluetooth session ended";
        Ok(handle)
    }

    pub fn end(mut self, reason: &'static str) {
        self.reason = reason;
    }
}

impl Drop for AdvertisementHandle {
    fn drop(&mut self) {
        let reason = self.reason;
        super::log_adapter_action("release advertisement connection", reason);
        self.io.abort();
    }
}
