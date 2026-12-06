//! Compile the production BlueZ health state and its regression tests in the selected consumer graph.
//! The vendor is an isolated Cargo workspace; dependency unit tests otherwise do not run with cache_rns.
#![cfg(all(target_os = "linux", feature = "linux-bluetooth"))]

#[path = "../../vendor/prns-diagnostics-92a9613/prns-interfaces-tokio/src/bluetooth_auto/linux_health.rs"]
mod bluez_health_contract;
