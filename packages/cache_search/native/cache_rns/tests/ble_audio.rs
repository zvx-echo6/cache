//! The device-wide Bluetooth audio flag the platform layer sets (its own test binary: the flag is process-wide).

use cache_rns::{set_device_bluetooth_audio, Speeds};

#[test]
fn the_platform_flag_reaches_every_speeds() {
    let speeds = Speeds::new();
    assert!(!speeds.bt_audio());
    set_device_bluetooth_audio(true);
    assert!(speeds.bt_audio() && Speeds::new().bt_audio());
    set_device_bluetooth_audio(false);
    assert!(!speeds.bt_audio());
}
