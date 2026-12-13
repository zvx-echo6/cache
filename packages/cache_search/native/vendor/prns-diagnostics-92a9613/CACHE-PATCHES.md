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

## linux-ble-peer, 2026-12-12 (follow-up): three fixes for BlueZ notifying every subscribed phone

- **File:** `prns-interfaces-tokio/src/bluetooth_auto/linux.rs`. Why: with `Fun`, BlueZ sends each notification to all subscribed phones, and the receiver's `Reassembler` (prns-core `framing.rs`) has no link id and treats seq 0 as a reset.
- **Whole frames:** `GattSink::send_frame` encodes every fragment of a frame first, and `CharacteristicWriter::write_fragments` holds the notifier lock across all of them, so two links' fragments never interleave. The notifier is wrapped in `FunNotifier` (BlueZ, or a channel in tests) behind `SharedNotifier`.
- **No broadcast Close:** `AcceptedLink::control_send` does not send `Control::Close` (it would reach, and could abort, another phone's handshake). The link is dropped or the handshake times out instead. Other control messages are unchanged.
- **Narrow claim:** `FunGatt::claim` gives a device writers only for the profile it wrote to (`fun_profile`: Native is control and data, Columba is rx and tx), so a Native phone leaves no half-open Columba entry in `pending_columba`.
- **Tests:** `concurrent_frames_on_one_notifier_never_interleave_their_fragments`, `a_close_is_not_notified_to_every_subscribed_phone`, `a_device_gets_writers_only_for_the_profile_it_wrote_to`.

## linux-ble-peer, 2026-12-13 — Limit Linux controller work during repeated peer setup

The Linux backend keeps the live advertisement handle for at least 30 seconds between peer-triggered replacements. Multiple requests share one deadline. Stopping the radio or advertising cancels a pending refresh. A failed outbound dial also gets a 30-second cooldown before that peer may interrupt discovery again. The failure table holds at most eight peers. If another in-flight dial fails while that table is full, one shared deadline covers addresses outside the table.

Both changes are local to the Linux backend. Reapply the registration changes in `linux.rs` and the failed-dial state in `linux_peer_lifecycle.rs` on a vendor update. The registration tests exercise bursts and cancellation. The lifecycle tests exercise repeat sightings, independent peers and bounded capacity.

## linux-ble-peer, 2026-12-13 — recover registrations after bluetoothd restarts

Keep the Linux system-bus owner watch and adapter-stream recovery in `prns-interfaces-tokio/src/bluetooth_auto/linux.rs`. Either loss signal invalidates the old GATT and advertisement handles. While the adapter is absent, retry after 1, 2 and 5 seconds, then every 10 seconds. Reconcile the previous advertising and scanning demand when the adapter returns. The Linux `bluetooth-auto` feature uses the same dbus and dbus-tokio packages as bluer. The watch observes org.freedesktop.DBus owner changes for org.bluez. Recovery opens a fresh bluer session so a re-enumerated adapter can register under its new name.

The owner watch resubscribes independently every 10 seconds after a failure. Restoring the watch triggers registration recovery because a previous owner could have exited during the monitoring gap. When Linux reports an adapter loss, the supervisor drops handshakes and members from the old adapter before accepting new connections. The `BleEvent::AdapterLost` variant is defined in `prns-core/src/interfaces/bluetooth_auto/backend.rs` and handled in `prns-interfaces-tokio/src/bluetooth_auto/runtime.rs`.

The recovery tests cover retry timing, loss coalescing, owner signals, advertising demand, resubscription without adapter events and reusing a peer address after loss. Confirm re-registration and phone subscription against a real adapter after a bluetoothd restart when updating this patch.
