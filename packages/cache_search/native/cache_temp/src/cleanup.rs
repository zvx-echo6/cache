//! Explicit temporary-output families from the recovery audit. Installed data,
//! resumable parts and snapshot stages containing moved source are not garbage.
use super::*;

fn digits(s: &str) -> bool { !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) }

pub fn sockets(root: &Path, role: &str, delete: bool) -> io::Result<u64> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileTypeExt;
        let prefix = format!("prns-wpa-{role}-");
        for entry in fs::read_dir(root)? {
            let entry = entry?;
            if !entry.file_type()?.is_socket() { continue; }
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some((pid, sequence)) = name.strip_prefix(&prefix).and_then(|s| s.split_once('-')) else { continue };
            if digits(sequence) && pid.parse::<u32>().is_ok_and(process_gone) && delete { remove(&entry.path())?; }
        }
    }
    #[cfg(not(unix))]
    let _ = (root, role, delete);
    Ok(0) // Socket pathnames contain no payload bytes.
}

pub fn system_sockets(root: &Path, delete: bool) -> io::Result<u64> {
    sockets(root, "cmd", delete)?;
    sockets(root, "mon", delete)
}

fn existing_lock(path: &Path) -> io::Result<Option<File>> {
    let m = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    if !m.is_file() { return Err(io::Error::other("temporary lock is not a regular file")); }
    let mut options = OpenOptions::new();
    options.read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    let file = options.open(path)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(std::fs::TryLockError::WouldBlock) => Err(io::Error::from(io::ErrorKind::WouldBlock)),
        Err(std::fs::TryLockError::Error(e)) => Err(e),
    }
}

/// Probe the existing writer lock in every supported namespace. A pending
/// output is created only AFTER its writer owns one of these permanent inodes.
/// No inode is created, cleared or unlinked by measurement or by this probe.
fn pending_locks(target: &Path) -> io::Result<Vec<File>> {
    let parent = target.parent().ok_or_else(|| io::Error::other("no parent"))?;
    let canonical = fs::canonicalize(parent)?.join(target.file_name().unwrap());
    let absolute = canonical.to_string_lossy();
    let dart = absolute.encode_utf16().fold(0x811c9dc5u32, |h, b| (h ^ u32::from(b)).wrapping_mul(0x01000193)) & 63;
    #[cfg(unix)]
    // SAFETY: geteuid has no arguments or side effects.
    let user = unsafe { libc::geteuid() };
    #[cfg(not(unix))]
    let user = 0;
    let mut locks = Vec::new();
    for path in [
        writer_lock_path(target, false)?,
        writer_lock_path(target, true)?,
        std::env::temp_dir().join(format!("cache-checkpoint-locks-{user}/{dart:02x}.lock")),
    ] {
        if let Some(file) = existing_lock(&path)? { locks.push(file); }
    }
    Ok(locks)
}

pub(super) fn pending_target(name: &str) -> Option<&str> {
    let base = ["-journal", "-wal", "-shm"].iter().find_map(|s| name.strip_suffix(s)).unwrap_or(name);
    base.strip_prefix('.').and_then(|s| s.strip_suffix(PENDING).or_else(|| s.strip_suffix(".cache-work"))).filter(|s| !s.is_empty())
}

/// Scratch recovery is also used by the PDF builder's startup path. Creation
/// owns the coordinator until the child directory holds its reader lease.
pub fn extract_scratch(root: &Path, delete: bool) -> io::Result<u64> {
    let Some(_coordinator) = Writer::try_external(&root.join("extract-coordinator"))? else { return Ok(0) };
    extract_scratch_locked(root, delete)
}

pub fn extract_scratch_locked(root: &Path, delete: bool) -> io::Result<u64> {
    let mut bytes = 0;
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        if !entry.file_type()?.is_dir() { continue; }
        let name = entry.file_name().to_string_lossy().into_owned();
        let Some(token) = name.strip_prefix("extract-") else { continue };
        let parts: Vec<_> = token.split('-').collect();
        if parts.len() != 3 || !parts.iter().all(|s| digits(s)) { continue; }
        match existing_lock(&entry.path().join(".lease.cache-write-lock")) {
            Ok(Some(_lease)) => bytes += reclaim(&entry.path(), delete)?,
            Ok(None) => {
                let old = entry.metadata()?.modified()?.elapsed().is_ok_and(|a| a >= Duration::from_secs(86400));
                if old && parts[0].parse::<u32>().ok().is_some_and(process_gone) { bytes += reclaim(&entry.path(), delete)?; }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => (),
            Err(e) => return Err(e),
        }
    }
    Ok(bytes)
}

/// Walk only app-owned roots, without following symlinks. Dart scratch folders
/// are deliberately left to TemporaryDirectory's shared recovery routine.
pub fn tree(root: &Path, delete: bool) -> io::Result<u64> {
    tree_with_retired(root, delete, false)
}

pub fn tree_with_retired(root: &Path, delete: bool, skip_packs: bool) -> io::Result<u64> {
    tree_with_options(root, delete, skip_packs, false)
}

pub fn tree_with_options(root: &Path, delete: bool, skip_packs: bool, scratch_parent: bool) -> io::Result<u64> {
    let excluded = skip_packs.then(|| root.join("packs"));
    walk(root, delete, excluded.as_deref(), scratch_parent)
}

pub fn tree_excluding(root: &Path, delete: bool, excluded: Option<&Path>) -> io::Result<u64> {
    walk(root, delete, excluded, false)
}

fn walk(root: &Path, delete: bool, excluded: Option<&Path>, scratch_parent: bool) -> io::Result<u64> {
    match fs::symlink_metadata(root) {
        Ok(m) if m.is_dir() => (),
        Ok(_) => return Ok(0),
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(0),
        Err(e) => return Err(e),
    }
    let mut bytes = 0;
    let mut extract = false;
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        let path = entry.path();
        // The retired intake is measured/deleted as one folder by the caller.
        if excluded == Some(path.as_path()) { continue; }
        if entry.file_type()?.is_symlink() { continue; }
        if let Some(target) = pending_target(&name) {
            if entry.file_type()?.is_dir() && !name.ends_with(".cache-work") { continue; }
            match pending_locks(&root.join(target)) {
                Ok(locks) if !locks.is_empty() => bytes += reclaim(&path, delete)?,
                Ok(_) => (), // No provable writer ownership; preserve it.
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => (),
                Err(e) => return Err(e),
            }
            continue;
        }
        if entry.file_type()?.is_dir() {
            // Never descend into an output whose live owner was excluded.
            if name.strip_prefix("extract-").is_some_and(|t| t.split('-').count() == 3 && t.split('-').all(digits)) { extract = true; continue; }
            let parent = root.file_name().and_then(|s| s.to_str()).unwrap_or("");
            if path.join(".lease.cache-write-lock").exists() ||
                (scratch_parent && (name.starts_with("own-library") || name.starts_with("template") || name.starts_with("pdfindex"))) ||
                (parent == "technical-recording-share" && name.starts_with("diagnostic-export-")) ||
                (parent == "pdf-text" && name.starts_with("pdf-text-")) ||
                (parent == "incoming" && name.starts_with(".template-")) { continue; }
            if let Some(token) = name.strip_prefix("fetch-").filter(|t| t.split('-').count() == 2 && t.split('-').all(digits)) {
                if legacy_reclaimable(&path, token, true) { bytes += reclaim(&path, delete)?; }
                continue;
            }
            if let Some((_, token)) = numeric_family(&name, ".work", false) {
                if legacy_reclaimable(&path, token, true) { bytes += reclaim(&path, delete)?; }
                continue;
            }
            bytes += walk(&path, delete, excluded, false)?;
            continue;
        }
        // Dynamic destination names are retained in the prefix; eligibility is
        // delegated to the exact startup dead-PID/grace predicate below.
        let family = if let Some((id, _)) = name.strip_prefix('.').and_then(|s| s.split_once(".sqlite.tmp")) {
            if !root.components().any(|c| c.as_os_str() == "store-share" || c.as_os_str() == "places-share") { continue; }
            if id.is_empty() || id.len() > 64 || !id.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_') { continue; }
            Some((format!(".{id}.sqlite.tmp"), "", true))
        } else if let Some((tile, _)) = name.strip_prefix('.').and_then(|s| s.split_once(".gph.")) {
            Some((format!(".{tile}.gph."), ".tmp", true))
        } else if let Some((target, _)) = name.strip_prefix('.').and_then(|s| s.split_once(".cache-store-")) {
            Some((format!(".{target}.cache-store-"), "", true))
        } else if name.starts_with("segments_manifest.json.") && name.ends_with(".tmp") {
            Some(("segments_manifest.json.".into(), ".tmp", true))
        } else if name.starts_with(".drop-install-") && name.ends_with(".part") {
            Some((".drop-install-".into(), ".part", true))
        } else if name.starts_with("drop-") && name.ends_with(".part") {
            Some(("drop-".into(), ".part", false))
        } else if name.starts_with("group-invites.") && name.ends_with(".tmp") {
            Some(("group-invites.".into(), ".tmp", false))
        } else if name.starts_with(".icon-") && name.ends_with(".tmp") {
            Some((".icon-".into(), ".tmp", false))
        } else if let Some((key, _)) = name.strip_prefix('.').and_then(|s| s.split_once(".i2p.")) {
            if key.len() == 64 && key.bytes().all(|b| b.is_ascii_hexdigit()) && name.ends_with(".tmp") {
                Some((format!(".{key}.i2p."), ".tmp", false))
            } else { None }
        } else if let Some((prefix, _)) = numeric_family(&name, ".staging", false).or_else(|| numeric_family(&name, ".tmp", root.components().any(|c| c.as_os_str() == "regions"))) {
            Some((prefix.into(), if name.ends_with(".staging") { ".staging" } else { ".tmp" }, true))
        } else if let Some((prefix, token)) = name.rsplit_once(".tmp") {
            if root.components().any(|c| c.as_os_str() == "layers") && token.split(['-', '.']).next().is_some_and(digits) { Some((format!("{prefix}.tmp"), "", true)) } else { None }
        } else { None };
        if let Some((prefix, suffix, pid)) = family {
            // One entry at a time avoids double counting companion families in
            // a dry run while retaining startup's token parsing and predicate.
            let token = name.strip_prefix(&prefix).and_then(|s| s.strip_suffix(suffix)).unwrap_or("");
            if legacy_reclaimable(&path, token, pid) { bytes += reclaim(&path, delete)?; }
        }
    }
    if extract { bytes += extract_scratch(root, delete)?; }
    Ok(bytes)
}

fn numeric_family<'a>(name: &'a str, suffix: &str, sequence: bool) -> Option<(&'a str, &'a str)> {
    let base = name.strip_prefix('.')?.strip_suffix(suffix)?;
    // Region writers used PID.SEQUENCE. Resolve that token after the known
    // destination extension, never mistake a dead sequence for a live PID.
    for extension in [".json.", ".tsv.", ".gph.", ".tar.gz."] {
        if let Some((_, token)) = base.rsplit_once(extension) {
            if (sequence || !token.contains('.')) && token.split(['.', '-']).all(digits) {
                return Some((&name[..name.len() - suffix.len() - token.len()], token));
            }
        }
    }
    if sequence {
        if let Some((before, seq)) = base.rsplit_once('.') {
            if let Some((target, pid)) = before.rsplit_once('.') {
                if !target.is_empty() && digits(pid) && digits(seq) {
                    let start = name.len() - suffix.len() - pid.len() - seq.len() - 1;
                    return Some((&name[..start], &base[base.len() - pid.len() - seq.len() - 1..]));
                }
            }
        }
    }
    let (target, token) = base.rsplit_once('.')?;
    if target.is_empty() || !token.split('-').all(digits) { return None; }
    // An unregistered dotted numeric destination is ambiguous: preserve it.
    if target.rsplit('.').next().is_some_and(digits) { return None; }
    Some((&name[..name.len() - suffix.len() - token.len()], token))
}
