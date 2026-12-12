# Cache patches to this vendored copy

A record of changes Cache made to this folder that must be kept (or re-applied) when the vendored Prns copy is bumped. Each patched spot is marked in the source with a comment starting `// cache patch (<board>, <date>):`. Older changes are recorded in `PROVENANCE.json`.

## linux-ble-peer, 2026-12-12: Linux GATT uses bluer `Fun` methods, not `Io`

- **File:** `prns-interfaces-tokio/src/bluetooth_auto/linux.rs`.
- **Problem:** with `CharacteristicWriteMethod::Io` and `CharacteristicNotifyMethod::Io`, BlueZ calls `AcquireWrite` / `AcquireNotify` and the helper answers with a UNIX_FD. On the test laptop (bluefin, Cache 0.1.0+4766970), bluetoothd lost its D-Bus connection about 1 ms after that reply every time a phone subscribed, then systemd restarted it and the GATT application was gone. Capture: `cache/results/2026-12-12_15-00-00 - Linux lid on AC and Bluetooth D-Bus capture bluefin/Report.md`, section 2.
- **Change:** all four GATT characteristics (`native_characteristic` for control and data, `columba_rx_characteristic`, `columba_tx_characteristic`) use `CharacteristicWriteMethod::Fun` and `CharacteristicNotifyMethod::Fun` (BlueZ `WriteValue` and `StartNotify`, no fd). The old `bluer::gatt::{CharacteristicReader, CharacteristicWriter}` and `characteristic_control()` are replaced by same-named local types and a local control stream (`FunGatt`, `FunControl`, `FunEvent`), so the rest of the file is unchanged:
  - the write callback queues each written value into the device's `CharacteristicReader` and announces a new reader with the device address;
  - the notify callback keeps the `CharacteristicNotifier`; `CharacteristicWriter::write_all` sends one notification per call.
- **Known differences from `Io`:**
  - BlueZ does not tell `StartNotify` which device subscribed, and notifications go to every subscribed device. A notifier is handed to each device that has written to the service (once per session).
  - There is no MTU from `AcquireNotify`. The carrier never used the MTU (it sends fixed `GATT_FRAGMENT_PAYLOAD` pieces), so nothing replaces it.
  - Write requests with a non-zero offset are refused (`InvalidOffset`).
- **Tests:** three unit tests at the end of the `tests` module of `linux.rs` (`fun_*`).
- **On a vendor bump:** re-apply the marked spots, then run `cargo test --locked -p cache_rns --features linux-bluetooth -p prns-interfaces-tokio --lib` and `cargo clippy --locked -p cache_rns --features linux-bluetooth --lib -- -D warnings` from `packages/cache_search/native`. The `current_sha256` values in `PROVENANCE.json` for `linux.rs` were not updated by this patch.
