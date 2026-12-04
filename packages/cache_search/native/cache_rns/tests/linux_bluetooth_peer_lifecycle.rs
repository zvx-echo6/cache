//! Exercise the production service-ownership and device-retention policy without
//! a BlueZ daemon or radio, inside the locked consumer dependency graph.
#![cfg(all(target_os = "linux", feature = "linux-bluetooth"))]

#[path = "../../vendor/prns-diagnostics-92a9613/prns-interfaces-tokio/src/bluetooth_auto/linux_peer_lifecycle.rs"]
mod bluez_peer_lifecycle;
