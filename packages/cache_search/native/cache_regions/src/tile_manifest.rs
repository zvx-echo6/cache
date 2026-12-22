//! Reusable inventory of the tile directory entries. Tile files and the Regions
//! database remain authoritative. A missing or changed directory is read from disk.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::OsString;
use std::fs;
use std::path::Path;

const MANIFEST: &str = ".routing-tile-manifest-v1";

fn decode(data: &[u8]) -> Option<BTreeMap<String, Directory>> {
    let (checksum, payload) = data.split_at_checked(4)?;
    if checksum != crc32fast::hash(payload).to_le_bytes() {
        return None;
    }
    bincode::deserialize(payload).ok()
}

#[derive(Clone, Copy, Deserialize, PartialEq, Serialize)]
struct Stamp {
    device: u64,
    inode: u64,
    changed: (i64, i64),
    modified: (i64, i64),
}

#[cfg(unix)]
fn stamp(dir: &Path) -> Option<Stamp> {
    use std::os::unix::fs::MetadataExt;

    let meta = fs::symlink_metadata(dir).ok()?;
    if !meta.is_dir() {
        return None;
    }
    Some(Stamp {
        device: meta.dev(),
        inode: meta.ino(),
        changed: (meta.ctime(), meta.ctime_nsec()),
        modified: (meta.mtime(), meta.mtime_nsec()),
    })
}

impl Stamp {
    fn settled(&self) -> bool {
        use std::time::{Duration, SystemTime, UNIX_EPOCH};
        let (secs, nanos) = self.changed;
        // A recent change can share the clock tick with a subsequent write.
        // Keep the raw stamp for change detection, but do not trust d_type
        // or reuse a manifest entry under such a stamp.
        secs >= 0 && nanos > 0
            && SystemTime::now().duration_since(UNIX_EPOCH).ok()
                .and_then(|now| now.checked_sub(Duration::new(secs as u64, nanos as u32)))
                .is_some_and(|age| age >= Duration::from_secs(1))
    }
}

#[cfg(not(unix))]
fn stamp(_dir: &Path) -> Option<Stamp> {
    None
}

#[derive(Default, Deserialize, Serialize)]
struct Directory {
    stamp: Option<Stamp>,
    tiles: Vec<String>,
    children: BTreeMap<OsString, Directory>,
}

impl Directory {
    fn scan(&mut self, root: &Path, relative: &Path, have: &mut HashSet<String>) -> bool {
        let dir = root.join(relative);
        let stamp_before = stamp(&dir);
        let reusable = stamp_before.as_ref().is_some_and(Stamp::settled);
        let reused = reusable && self.stamp == stamp_before && stamp(&dir) == stamp_before;
        if !reused {
            if !self.read_entries(&dir, relative, stamp_before, reusable) {
                self.read_entries(&dir, relative, stamp(&dir), false);
            }
        }
        have.extend(self.tiles.iter().cloned());
        // A leaf can change without touching any ancestor's timestamp.
        let mut changed = !reused;
        self.children.retain(|name, child| {
            let relative = relative.join(name);
            // A cached child may have been removed or replaced by a symlink.
            if !fs::symlink_metadata(root.join(&relative)).is_ok_and(|m| m.is_dir()) {
                changed = true;
                self.stamp = None;
                return false;
            }
            changed |= child.scan(root, &relative, have);
            true
        });
        changed
    }

    fn read_entries(&mut self, dir: &Path, relative: &Path, stamp_before: Option<Stamp>, use_hints: bool) -> bool {
        self.stamp = None;
        self.tiles.clear();
        let mut old_children = std::mem::take(&mut self.children);
        // A directory can be listable without allowing lookup of its entries.
        // Match the old per-tile stat in that case, even when d_type is known.
        if fs::symlink_metadata(dir.join(".")).is_err() {
            return true;
        }
        let mut clean = cache_temp::recover_external(dir).is_ok();
        let Ok(entries) = fs::read_dir(dir) else { return true };
        for entry in entries {
            let Ok(entry) = entry else {
                clean = false;
                continue;
            };
            let name = entry.file_name();
            if name.to_string_lossy().starts_with('.') {
                // A remaining temporary file may have a live owner now and
                // become recoverable by the next open, without a stamp change.
                clean = false;
                if let Some((_, token)) = name.to_str().and_then(|s| s.strip_prefix('.'))
                    .and_then(|s| s.strip_suffix(".tmp")).and_then(|s| s.split_once(".gph."))
                {
                    let path = entry.path();
                    if cache_temp::legacy_reclaimable(&path, token, true) {
                        let _ = cache_temp::reclaim(&path, true);
                    }
                }
                continue;
            }
            let kind = if use_hints {
                entry.file_type()
            } else {
                fs::symlink_metadata(entry.path()).map(|m| m.file_type())
            };
            match kind {
                Ok(kind) if kind.is_dir() => {
                    let child = old_children.remove(&name).unwrap_or_default();
                    self.children.insert(name, child);
                }
                Ok(kind) if kind.is_file() => {
                    if let Some(path) = relative.join(&name).to_str().and_then(|s| s.strip_suffix(".gph")) {
                        let path = path.replace('\\', "/");
                        if super::geo::parse_tile_path(&path).is_some() {
                            self.tiles.push(path);
                        }
                    }
                }
                Err(_) => clean = false,
                _ => {}
            }
        }
        let stable = stamp(dir) == stamp_before;
        if clean && use_hints && stable {
            self.stamp = stamp_before;
        }
        if !stable && !use_hints {
            // The second pass is bounded. Keep only entries we can still
            // confirm and leave this directory out of the reusable manifest.
            self.tiles.retain(|tile| {
                let name = tile.rsplit('/').next().unwrap_or(tile);
                fs::symlink_metadata(dir.join(format!("{name}.gph"))).is_ok_and(|m| m.is_file())
            });
        }
        stable
    }
}

pub(super) struct Manifest(BTreeMap<String, Directory>);

impl Manifest {
    pub(super) fn save(self, dir: &Path) {
        if let Ok(payload) = bincode::serialize(&self.0) {
            let mut data = crc32fast::hash(&payload).to_le_bytes().to_vec();
            data.extend(payload);
            let _ = super::write_whole(&dir.join(MANIFEST), &data, 0);
        }
    }
}

pub(super) fn load(dir: &Path, keep: &[String]) -> (HashMap<String, HashSet<String>>, Option<Manifest>) {
    let mut cached = fs::read(dir.join(MANIFEST)).ok().and_then(|data| decode(&data)).unwrap_or_default();
    let mut manifest = BTreeMap::new();
    let mut present = HashMap::new();
    let mut changed = false;
    for build in keep {
        let mut snapshot = cached.remove(build).unwrap_or_default();
        let mut have = HashSet::new();
        changed |= snapshot.scan(&dir.join("tiles").join(build), Path::new(""), &mut have);
        manifest.insert(build.clone(), snapshot);
        present.insert(build.clone(), have);
    }
    let updated = (cfg!(unix) && (changed || !cached.is_empty())).then_some(Manifest(manifest));
    (present, updated)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::os::unix::fs::PermissionsExt;

    fn load(dir: &Path, keep: &[String]) -> HashMap<String, HashSet<String>> {
        let (present, manifest) = super::load(dir, keep);
        if let Some(manifest) = manifest {
            manifest.save(dir);
        }
        present
    }

    #[test]
    fn manifest_reconciles_deep_changes_and_recovers_if_corrupt() {
        let dir = std::env::temp_dir().join(format!("cache-routing-manifest-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        struct Cleanup(std::path::PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(dir.clone());
        let tiles = dir.join("tiles/build/2/000");
        let leaf = tiles.join("763");
        let other = tiles.join("749");
        fs::create_dir_all(&leaf).unwrap();
        fs::create_dir_all(&other).unwrap();
        fs::write(leaf.join("464.gph"), b"original").unwrap();
        fs::write(other.join("119.gph"), b"other").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(1100));

        let keep = ["build".to_owned()];
        let expected = HashSet::from(["2/000/763/464".to_owned(), "2/000/749/119".to_owned()]);
        assert_eq!(load(&dir, &keep)["build"], expected);
        let manifest = fs::read(dir.join(MANIFEST)).unwrap();
        let decoded = decode(&manifest).unwrap();
        assert!(decoded["build"].children[std::ffi::OsStr::new("2")]
            .children[std::ffi::OsStr::new("000")].children[std::ffi::OsStr::new("763")].stamp.is_some());
        assert_eq!(load(&dir, &keep)["build"], expected);
        assert_eq!(fs::read(dir.join(MANIFEST)).unwrap(), manifest);

        fs::remove_file(leaf.join("464.gph")).unwrap();
        fs::write(leaf.join("465.gph"), b"new tile").unwrap();
        symlink(leaf.join("465.gph"), leaf.join("466.gph")).unwrap();
        fs::rename(&other, dir.join("outside")).unwrap();
        symlink(dir.join("outside"), &other).unwrap();
        let repaired = HashSet::from(["2/000/763/465".to_owned()]);
        assert_eq!(load(&dir, &keep)["build"], repaired);

        fs::write(dir.join(MANIFEST), b"corrupt").unwrap();
        assert_eq!(load(&dir, &keep)["build"], repaired);
        assert_eq!(fs::read(leaf.join("465.gph")).unwrap(), b"new tile");

        let permissions = fs::metadata(&leaf).unwrap().permissions();
        fs::set_permissions(&leaf, fs::Permissions::from_mode(0o400)).unwrap();
        let can_lookup = fs::symlink_metadata(leaf.join("465.gph")).is_ok();
        let visible = load(&dir, &keep)["build"].contains("2/000/763/465");
        fs::set_permissions(&leaf, permissions).unwrap();
        assert_eq!(visible, can_lookup);
    }
}
