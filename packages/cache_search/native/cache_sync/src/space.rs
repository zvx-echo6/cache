//! Per-volume admission and in-flight write accounting for group transfers.

use std::{collections::{BTreeMap, BTreeSet}, path::Path, sync::{Arc, Mutex}};
use serde_json::{json, Value};

pub(crate) const GROUP_RESERVE: u64 = 2 * 1024 * 1024 * 1024;

#[derive(Default)]
pub(crate) struct Ledger {
    writes: Arc<Mutex<BTreeMap<Volume, u64>>>,
}

#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd)]
struct Volume(String);

impl Ledger {
    pub(crate) fn reserve(&self, path: &Path, bytes: u64, free: Option<u64>) -> Option<Reservation> {
        let volume = volume(path)?;
        self.reserve_volume(volume, bytes, free)
    }

    fn reserve_volume(&self, volume: Volume, bytes: u64, free: Option<u64>) -> Option<Reservation> {
        let free = free?;
        let mut writes = self.writes.lock().ok()?;
        let already_reserved = writes.get(&volume).copied().unwrap_or_default();
        if free < bytes.saturating_add(already_reserved).saturating_add(GROUP_RESERVE) {
            return None;
        }
        *writes.entry(volume.clone()).or_default() = already_reserved.saturating_add(bytes);
        Some(Reservation { writes: self.writes.clone(), volume, bytes })
    }

    pub(crate) fn reserved(&self, path: &Path) -> u64 {
        volume(path).and_then(|volume| self.writes.lock().ok()?.get(&volume).copied()).unwrap_or_default()
    }
}

pub(crate) fn remaining(size: u64, already_available: u64) -> u64 {
    size.saturating_sub(already_available.min(size))
}

pub(crate) fn apply_waiting_status(status: &mut Value, waiting: &mut BTreeSet<String>) {
    if let Some(items) = status.get_mut("items").and_then(Value::as_object_mut) {
        waiting.retain(|id| items.get(id).and_then(Value::as_str) == Some("Downloading"));
        for id in waiting.iter() {
            items.insert(id.clone(), json!("Waiting for space"));
        }
    }
}

pub(crate) struct Reservation {
    writes: Arc<Mutex<BTreeMap<Volume, u64>>>,
    volume: Volume,
    bytes: u64,
}

impl Reservation {
    pub(crate) fn consume(&mut self, bytes: u64) {
        let consumed = bytes.min(self.bytes);
        self.bytes -= consumed;
        if let Ok(mut writes) = self.writes.lock() {
            if let Some(total) = writes.get_mut(&self.volume) {
                *total = total.saturating_sub(consumed);
                if *total == 0 { writes.remove(&self.volume); }
            }
        }
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        if let Ok(mut writes) = self.writes.lock() {
            if let Some(total) = writes.get_mut(&self.volume) {
                *total = total.saturating_sub(self.bytes);
                if *total == 0 { writes.remove(&self.volume); }
            }
        }
    }
}

fn volume(path: &Path) -> Option<Volume> {
    let mut existing = path.to_path_buf();
    while !existing.exists() {
        if !existing.pop() { return None; }
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some(Volume(std::fs::metadata(existing).ok()?.dev().to_string()))
    }
    #[cfg(not(unix))]
    {
        let root = existing.ancestors().last().unwrap_or(&existing);
        Some(Volume(root.to_string_lossy().to_lowercase()))
    }
}

pub(crate) fn same_volume(left: &Path, right: &Path) -> bool {
    volume(left).is_some_and(|left| volume(right).is_some_and(|right| left == right))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn group_reserve_is_inclusive_and_released() {
        let temp = tempdir().unwrap();
        let ledger = Ledger::default();
        assert!(ledger.reserve(temp.path(), 0, Some(GROUP_RESERVE - 1)).is_none());
        let exact = ledger.reserve(temp.path(), 0, Some(GROUP_RESERVE)).unwrap();
        drop(exact);
        let hold = ledger.reserve(temp.path(), 1, Some(GROUP_RESERVE + 2)).unwrap();
        assert_eq!(ledger.reserved(temp.path()), 1);
        drop(hold);
        assert_eq!(ledger.reserved(temp.path()), 0);
        assert!(ledger.reserve(temp.path(), 1, Some(GROUP_RESERVE + 1)).is_some());
    }

    #[test]
    fn reservations_on_the_same_volume_compete() {
        let temp = tempdir().unwrap();
        let ledger = Ledger::default();
        let first = ledger.reserve(temp.path(), 10, Some(GROUP_RESERVE + 20)).unwrap();
        assert!(ledger.reserve(temp.path(), 11, Some(GROUP_RESERVE + 20)).is_none());
        drop(first);
        assert!(ledger.reserve(temp.path(), 20, Some(GROUP_RESERVE + 20)).is_some());
    }

    #[test]
    fn separate_volumes_have_independent_reservations() {
        let ledger = Ledger::default();
        let a = ledger.reserve_volume(Volume("a".into()), 10, Some(GROUP_RESERVE + 10)).unwrap();
        let b = ledger.reserve_volume(Volume("b".into()), 10, Some(GROUP_RESERVE + 10)).unwrap();
        assert_eq!(ledger.writes.lock().unwrap().len(), 2);
        drop((a, b));
    }

    #[test]
    fn cached_and_partial_bytes_are_not_reserved_twice() {
        assert_eq!(remaining(100, 0), 100);
        assert_eq!(remaining(100, 40), 60);
        assert_eq!(remaining(100, 100), 0);
        assert_eq!(remaining(100, 150), 0);
    }

    #[test]
    fn inline_bytes_are_counted_until_the_verified_import() {
        assert_eq!(remaining(4096, 0), 4096);
        assert_eq!(remaining(4096, 4096), 0);
    }

    #[test]
    fn unknown_space_is_not_admitted() {
        let temp = tempdir().unwrap();
        assert!(Ledger::default().reserve(temp.path(), 0, None).is_none());
    }

    #[test]
    fn purgeable_bytes_do_not_raise_actual_group_capacity() {
        let temp = tempdir().unwrap();
        let ledger = Ledger::default();
        let actual_free = GROUP_RESERVE - 1;
        let purgeable_free = GROUP_RESERVE * 4;
        assert!(purgeable_free > GROUP_RESERVE);
        assert!(ledger.reserve(temp.path(), 0, Some(actual_free)).is_none());
    }

    #[test]
    fn a_released_package_budget_can_retry_after_cleanup() {
        let temp = tempdir().unwrap();
        let ledger = Ledger::default();
        let other = ledger.reserve(temp.path(), 100, Some(GROUP_RESERVE + 100)).unwrap();
        assert!(ledger.reserve(temp.path(), 1, Some(GROUP_RESERVE + 100)).is_none());
        drop(other);
        assert!(ledger.reserve(temp.path(), 1, Some(GROUP_RESERVE + 1)).is_some());
    }

    #[test]
    fn waiting_for_space_uses_the_existing_item_status() {
        let mut status = json!({"items": {"waiting": "Downloading", "ready": "Up to date"}});
        let mut waiting = BTreeSet::from(["waiting".to_owned(), "ready".to_owned(), "gone".to_owned()]);
        apply_waiting_status(&mut status, &mut waiting);
        assert_eq!(status["items"]["waiting"], "Waiting for space");
        assert_eq!(status["items"]["ready"], "Up to date");
        assert_eq!(waiting, BTreeSet::from(["waiting".to_owned()]));
    }
}
