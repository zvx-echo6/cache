//! BlueZ signals for the selected adapter, and the local advertisement's Release callback.

use std::pin::Pin;
use std::time::Duration;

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
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let owner = watch.owner.clone();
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
