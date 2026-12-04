//! The browser's own-book delete uses the same authority as the phone: remove
//! the selected book's synced packs and content-addressed PDFs from My books.
//! The helper remains the single owner of rebuilding the local shard and lists.
//! Bookshelves history and linked-folder originals are never delete targets.

use super::*;
use cache_shelves::library::PackFacts;
use std::collections::BTreeSet;
use std::io::ErrorKind;

/// The same folder convention as ownlib.rs and app/lib/sharing/share_rules.dart.
const OWN_PREFIX: &str = "my-books";

fn files_changed() -> ApiErr {
    err(409, "book_files_changed", "The book's files changed or could not be verified. Refresh the Library and try again.")
}

/// A missing entry is fine during a repeated delete. Symlinks and unexpected
/// entry types are refused, including symlinks in either containing directory.
fn plain_entry(path: &Path, directory: bool) -> Result<bool, ApiErr> {
    match std::fs::symlink_metadata(path) {
        Ok(m) if (directory && m.file_type().is_dir()) || (!directory && m.file_type().is_file()) => Ok(true),
        Ok(_) => Err(files_changed()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(_) => Err(files_changed()),
    }
}

fn own_library(dir: &Path, root: &Path) -> Result<bool, ApiErr> {
    if !dir.file_name().is_some_and(|n| n.to_string_lossy().starts_with(OWN_PREFIX)) {
        return Ok(false);
    }
    if !plain_entry(dir, true)? {
        return Ok(false);
    }
    let real = dir.canonicalize().map_err(|_| files_changed())?;
    if real.parent() != Some(root) {
        return Err(files_changed());
    }
    let settings = dir.join("cache-library.json");
    if !plain_entry(&settings, false)? {
        return Ok(false);
    }
    let bytes = std::fs::read(settings).map_err(|_| files_changed())?;
    let value: Value = serde_json::from_slice(&bytes).map_err(|_| files_changed())?;
    Ok(value.get("own") == Some(&Value::Bool(true)))
}

fn pdf_hash(copy: &PackFacts) -> Result<String, ApiErr> {
    let hash = copy.source_blake3.as_deref().unwrap_or(&copy.copy);
    if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(files_changed());
    }
    Ok(hash.to_ascii_lowercase())
}

struct Targets {
    copies: usize,
    packs: BTreeSet<PathBuf>,
    pdfs: BTreeSet<PathBuf>,
}

/// Open the parent beneath the held library root again at deletion time. On
/// Linux a rename or symlink swap after preflight cannot redirect the unlink.
#[cfg(unix)]
fn remove_target(root: &Path, relative: &Path) -> std::io::Result<()> {
    use std::ffi::CString;
    use std::os::{fd::AsRawFd, unix::ffi::OsStrExt};
    let parent = relative.parent().ok_or_else(|| std::io::Error::from(ErrorKind::InvalidInput))?;
    let directory = super::linked_source::open_beneath(root, parent)?;
    let name = relative.file_name().ok_or_else(|| std::io::Error::from(ErrorKind::InvalidInput))?;
    let name = CString::new(name.as_bytes()).map_err(|_| std::io::Error::from(ErrorKind::InvalidInput))?;
    // SAFETY: the parent descriptor is owned and live; name is one NUL-terminated
    // basename. unlinkat with zero flags cannot follow a final-component link.
    if unsafe { libc::unlinkat(directory.as_raw_fd(), name.as_ptr(), 0) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(not(unix))]
fn remove_target(root: &Path, relative: &Path) -> std::io::Result<()> {
    // As with the linked-source reader's non-Unix fallback, validate every
    // component again. The Linux implementation above also protects rename races.
    let mut path = root.to_path_buf();
    for component in relative.components() {
        let std::path::Component::Normal(name) = component else {
            return Err(std::io::Error::from(ErrorKind::InvalidInput));
        };
        path.push(name);
        if std::fs::symlink_metadata(&path)?.file_type().is_symlink() {
            return Err(std::io::Error::from(ErrorKind::PermissionDenied));
        }
    }
    std::fs::remove_file(path)
}

impl BuildService {
    /// `POST /api/build/bookshelves/delete {"book": <resolved book id>}`.
    /// The client never supplies a path, library folder, PDF hash or pack name.
    /// All copies in eligible own libraries are selected from the host's view.
    pub fn delete_own_book(&self, body: &[u8]) -> Result<Value, ApiErr> {
        let value: Value = serde_json::from_slice(body).map_err(|_| err(400, "bad_json", "the body is not JSON"))?;
        let book = value.get("book").and_then(Value::as_str).filter(|s| !s.is_empty() && s.len() <= 1024 && !s.contains('\0'))
            .ok_or_else(|| err(400, "invalid", "A Bookshelves book id is required."))?;
        let _g = lock(&self.ops);
        let shelves = self.shelves().map_err(|e| err(500, "server_error", e))?;
        let selected = shelves.resolved.book_of(book).ok_or_else(|| err(404, "not_found", "The book is no longer on the Bookshelves."))?;
        let copies: BTreeSet<&str> = selected.copies.iter().map(|c| c.copy.as_str()).collect();
        let root = self.libs_dir().canonicalize().map_err(|_| files_changed())?;
        let mut targets = Targets { copies: 0, packs: BTreeSet::new(), pdfs: BTreeSet::new() };

        // Validate the entire selection before removing anything. A downloaded,
        // shared or server-built library is never eligible just by book id.
        for library in &shelves.libs {
            if !library.copies.iter().any(|c| copies.contains(c.copy.as_str())) || !own_library(&library.dir, &root)? {
                continue;
            }
            let packs = library.dir.join("packs");
            let pdfs = library.dir.join("bookshelf");
            let has_packs = plain_entry(&packs, true)?;
            let has_pdfs = plain_entry(&pdfs, true)?;
            let names: Vec<_> = if has_packs {
                std::fs::read_dir(&packs).map_err(|_| files_changed())?
                    .collect::<Result<Vec<_>, _>>().map_err(|_| files_changed())?
            } else {
                Vec::new()
            };
            for copy in library.copies.iter().filter(|c| copies.contains(c.copy.as_str())) {
                if !cache_builder::pack::valid_doc_id(&copy.doc_id) {
                    return Err(files_changed());
                }
                let hash = pdf_hash(copy)?;
                let prefix = format!("{}@", copy.doc_id);
                for entry in &names {
                    let name = entry.file_name().to_string_lossy().into_owned();
                    if name.starts_with(&prefix) && name.ends_with(".cdoc") && plain_entry(&entry.path(), false)? {
                        targets.packs.insert(entry.path());
                    }
                }
                // A user may have separated two copies that still refer to the
                // same PDF. Keep a content file another surviving book needs.
                let shared_pdf = library.copies.iter().filter(|c| !copies.contains(c.copy.as_str()))
                    .any(|c| pdf_hash(c).is_ok_and(|other| other == hash));
                let pdf = pdfs.join(format!("{hash}.pdf"));
                if has_pdfs && !shared_pdf && plain_entry(&pdf, false)? {
                    targets.pdfs.insert(pdf);
                }
                targets.copies += 1;
            }
        }
        if targets.copies == 0 {
            return Err(err(403, "not_own_book", "This book is not in one of your own libraries on this host."));
        }

        // Packs go first, as on the phone. A crash can leave an unlisted PDF but
        // cannot leave a listed book whose only content was deliberately freed.
        let removed = (|| {
            for path in targets.packs.iter().chain(targets.pdfs.iter()) {
                let relative = path.strip_prefix(self.libs_dir()).map_err(|_| files_changed())?;
                match remove_target(&root, relative) {
                    Ok(()) => {}
                    Err(e) if e.kind() == ErrorKind::NotFound => {}
                    Err(_) => return Err(err(500, "delete_failed", "The host could not remove all of this book's files.")),
                }
            }
            Ok(())
        })();
        // Also repair derived state after a partial filesystem failure. This
        // wakes the existing helper owner; busy native jobs are retried there.
        self.rescan();
        self.rebuild_view_quietly();
        removed?;
        Ok(json!({"removed": true, "copies": targets.copies}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::libbuild::tests::rig_with;
    use crate::TempDir;
    use cache_shelves::{By, Event, Kind};
    use std::sync::atomic::AtomicUsize;

    fn facts(doc: &str) -> PackFacts {
        PackFacts {
            copy: doc.into(), doc_id: doc.into(), version: 2, title: doc.into(),
            source_blake3: Some(blake3::hash(doc.as_bytes()).to_hex().to_string()),
            ..Default::default()
        }
    }

    fn library(service: &BuildService, name: &str, own: bool, books: &[PackFacts]) -> PathBuf {
        let dir = service.libs_dir().join(name);
        std::fs::create_dir_all(dir.join("packs")).unwrap();
        std::fs::create_dir_all(dir.join("bookshelf")).unwrap();
        std::fs::write(dir.join("cache-library.json"), json!({"library_id": name, "own": own}).to_string()).unwrap();
        std::fs::write(dir.join("copies.jsonl"), books.iter().map(|b| format!("{}\n", b.to_copies_line())).collect::<String>()).unwrap();
        for book in books {
            for version in [1, 2] {
                std::fs::write(dir.join("packs").join(cache_builder::pack::pack_file_name(&book.doc_id, version)), b"pack").unwrap();
            }
            std::fs::write(dir.join("bookshelf").join(format!("{}.pdf", pdf_hash(book).unwrap())), b"stored PDF").unwrap();
        }
        dir
    }

    fn delete(service: &BuildService, book: &str) -> Result<Value, ApiErr> {
        service.delete_own_book(json!({"book": book}).to_string().as_bytes())
    }

    #[test]
    fn deleting_own_copies_removes_all_pack_versions_and_pdfs_but_preserves_other_files_and_history() {
        let d = TempDir::new("own-book-delete");
        let scans = Arc::new(AtomicUsize::new(0));
        let count = scans.clone();
        let (service, _) = rig_with(&d, BuildConfig { on_rescan: Some(Arc::new(move || { count.fetch_add(1, Ordering::SeqCst); })), ..BuildConfig::default() });
        let aid = facts("aid");
        let bees = facts("bees");
        let first = library(&service, "my-books", true, &[aid.clone(), bees.clone()]);
        let second = library(&service, "my-books-2", true, std::slice::from_ref(&aid));
        let published = library(&service, "field", false, std::slice::from_ref(&aid));
        let original = d.0.join("original.pdf");
        std::fs::write(&original, b"original").unwrap();
        std::fs::write(first.join("packs/aid-other@1.cdoc"), b"another document").unwrap();
        let log = service.shelves_dir().join("log/phone.jsonl");
        std::fs::create_dir_all(log.parent().unwrap()).unwrap();
        let history = format!("{}\n", Event::new(1, "phone", Kind::Assign { copy: "aid".into(), div: "210".into(), seq: 1 }).to_line());
        std::fs::write(&log, &history).unwrap();
        let before = scans.load(Ordering::SeqCst);
        assert_eq!(delete(&service, "aid").unwrap(), json!({"removed": true, "copies": 2}));
        for dir in [&first, &second] {
            for version in [1, 2] {
                assert!(!dir.join(format!("packs/aid@{version}.cdoc")).exists());
            }
            assert!(!dir.join(format!("bookshelf/{}.pdf", pdf_hash(&aid).unwrap())).exists());
            assert!(dir.join("cache-library.json").is_file());
        }
        assert!(first.join("packs/bees@2.cdoc").is_file());
        assert!(first.join(format!("bookshelf/{}.pdf", pdf_hash(&bees).unwrap())).is_file());
        assert!(first.join("packs/aid-other@1.cdoc").is_file());
        assert!(published.join("packs/aid@2.cdoc").is_file());
        assert!(published.join(format!("bookshelf/{}.pdf", pdf_hash(&aid).unwrap())).is_file());
        assert_eq!(std::fs::read(&original).unwrap(), b"original");
        assert_eq!(std::fs::read_to_string(&log).unwrap(), history);
        assert_eq!(scans.load(Ordering::SeqCst), before + 1, "the helper is asked to rebuild its derived shard and lists");
    }

    #[test]
    fn own_deletion_requires_both_the_folder_convention_and_the_ownership_flag() {
        let d = TempDir::new("own-book-ownership");
        let (service, _) = rig_with(&d, BuildConfig::default());
        let published = library(&service, "field", true, &[facts("published")]);
        let shared = library(&service, "my-books-shared", false, &[facts("shared")]);
        for book in ["published", "shared"] {
            assert_eq!(delete(&service, book).unwrap_err().code, "not_own_book");
        }
        assert!(published.join("packs/published@2.cdoc").is_file());
        assert!(shared.join("packs/shared@2.cdoc").is_file());
        assert_eq!(delete(&service, "../../original.pdf").unwrap_err().status, 404);
        for bad in [b"no JSON".as_slice(), b"{}", b"{\"book\":42}"] {
            assert_eq!(service.delete_own_book(bad).unwrap_err().status, 400);
        }
    }

    #[test]
    fn damaged_metadata_is_refused_before_any_selected_copy_is_removed() {
        let d = TempDir::new("own-book-paths");
        let (service, _) = rig_with(&d, BuildConfig::default());
        let aid = facts("aid");
        let first = library(&service, "my-books", true, std::slice::from_ref(&aid));
        let second = library(&service, "my-books-2", true, std::slice::from_ref(&aid));
        let original = d.0.join("original.pdf");
        std::fs::write(&original, b"original").unwrap();
        let mut bad_hash = aid.clone();
        bad_hash.source_blake3 = Some("../../original".into());
        std::fs::write(second.join("copies.jsonl"), format!("{}\n", bad_hash.to_copies_line())).unwrap();
        assert_eq!(delete(&service, "aid").unwrap_err().code, "book_files_changed");
        assert!(first.join("packs/aid@2.cdoc").is_file(), "all copies are checked before the first deletion");
        let mut bad_doc = aid;
        bad_doc.doc_id = "../../original".into();
        std::fs::write(second.join("copies.jsonl"), format!("{}\n", bad_doc.to_copies_line())).unwrap();
        assert_eq!(delete(&service, "../../original").unwrap_err().code, "book_files_changed");
        assert_eq!(std::fs::read(original).unwrap(), b"original");
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_pack_directories_and_files_cannot_reach_originals() {
        use std::os::unix::fs::symlink;
        let d = TempDir::new("own-book-symlinks");
        let (service, _) = rig_with(&d, BuildConfig::default());
        let aid = facts("aid");
        let own = library(&service, "my-books", true, std::slice::from_ref(&aid));
        let outside = d.0.join("originals");
        std::fs::rename(own.join("packs"), &outside).unwrap();
        symlink(&outside, own.join("packs")).unwrap();
        assert_eq!(delete(&service, "aid").unwrap_err().code, "book_files_changed");
        assert!(outside.join("aid@2.cdoc").is_file());
        std::fs::remove_file(own.join("packs")).unwrap();
        std::fs::create_dir(own.join("packs")).unwrap();
        symlink(outside.join("aid@2.cdoc"), own.join("packs/aid@2.cdoc")).unwrap();
        assert_eq!(delete(&service, "aid").unwrap_err().code, "book_files_changed");
        assert!(outside.join("aid@2.cdoc").is_file());
        assert!(own.join(format!("bookshelf/{}.pdf", pdf_hash(&aid).unwrap())).is_file());
    }

    #[cfg(unix)]
    #[test]
    fn a_directory_swapped_after_preflight_cannot_redirect_the_unlink() {
        use std::os::unix::fs::symlink;
        let d = TempDir::new("own-book-unlink-race");
        let (service, _) = rig_with(&d, BuildConfig::default());
        let own = library(&service, "my-books", true, &[facts("aid")]);
        let root = service.libs_dir().canonicalize().unwrap();
        let target = Path::new("my-books/packs/aid@2.cdoc");
        assert!(plain_entry(&root.join(target), false).unwrap());
        let originals = d.0.join("originals");
        std::fs::rename(own.join("packs"), &originals).unwrap();
        symlink(&originals, own.join("packs")).unwrap();
        assert!(remove_target(&root, target).is_err());
        assert_eq!(std::fs::read(originals.join("aid@2.cdoc")).unwrap(), b"pack");
    }

    #[test]
    fn a_pdf_still_referenced_by_another_book_is_kept() {
        let d = TempDir::new("own-book-shared-pdf");
        let (service, _) = rig_with(&d, BuildConfig::default());
        let aid = facts("aid");
        let mut other = facts("other");
        other.source_blake3 = aid.source_blake3.clone();
        let own = library(&service, "my-books", true, &[aid.clone(), other]);
        let log = service.shelves_dir().join("log/phone.jsonl");
        std::fs::create_dir_all(log.parent().unwrap()).unwrap();
        std::fs::write(&log, format!("{}\n", Event::new(1, "phone", Kind::NotSame { copy: "aid".into(), with: "other".into(), by: By::User }).to_line())).unwrap();
        assert_eq!(delete(&service, "aid").unwrap()["copies"], 1);
        assert!(!own.join("packs/aid@2.cdoc").exists());
        assert!(own.join("packs/other@2.cdoc").is_file());
        assert!(own.join(format!("bookshelf/{}.pdf", pdf_hash(&aid).unwrap())).is_file());
    }
}
