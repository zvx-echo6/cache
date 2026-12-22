//! Read-only inputs for the local group share-choices API.

use super::*;
use serde::Serialize;
use sha2::{Digest, Sha256};

#[derive(Serialize)]
pub struct ShareNotebook {
    pub id: String,
    pub name: String,
    pub private: bool,
    pub places: bool,
    pub origin: Option<String>,
    pub linked_origin: bool,
    pub definition_bytes: u64,
    revision: i64,
    pub entries: Vec<ShareEntry>,
}

#[derive(Serialize)]
pub struct ShareEntry {
    id: String,
    revision: i64,
    pub private: bool,
    pub origin: Option<String>,
    pub bytes: u64,
    photos: Vec<SharePhoto>,
}

#[derive(Serialize)]
struct SharePhoto {
    id: String,
    bytes: u64,
    modified: Option<(u64, u32)>,
}

fn derived_uuid(parts: [&str; 2]) -> String {
    let bytes = serde_json::to_vec(&parts).expect("a fixed array of strings serializes");
    let digest = Sha256::digest(bytes);
    let mut uuid: [u8; 16] = digest[..16].try_into().expect("16 digest bytes");
    uuid[6] = (uuid[6] & 0x0f) | 0x80;
    uuid[8] = (uuid[8] & 0x0f) | 0x80;
    uuid::Uuid::from_bytes(uuid).to_string()
}

pub(super) fn namespace(c: &Connection) -> Result<String> {
    Ok(c.query_row(
        "SELECT value FROM meta WHERE key='group_notebook_namespace'",
        [],
        |row| row.get(0),
    )?)
}

pub(super) fn portable_uuid(namespace: &str, local_id: &str) -> String {
    derived_uuid([namespace, local_id])
}

/// Matches the role identity used by the Dart group notebook projector.
pub fn group_places_uuid(group: &str) -> String {
    derived_uuid(["cache-saved-places-v1", group])
}

/// The live definitions and their available payload sizes. Draft entries and
/// non-photo attachments are outside the group notebook package.
pub fn share_inventory(path: &Path) -> Result<Vec<ShareNotebook>> {
    match std::fs::metadata(path) {
        Ok(metadata) if metadata.is_file() => {}
        _ => {
            return Err(Error {
                code: "io",
                message: "Notebook inventory is unreadable".into(),
            })
        }
    }
    let mut c = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    c.busy_timeout(std::time::Duration::from_secs(1))?;
    let tx = c.transaction()?;
    let namespace = namespace(&tx)?;
    let places = saved_places_id(&tx)?;
    let mut identity = tx.prepare(
        "SELECT coalesce(i.sync_id, s.sync_id), i.display_name, i.stored_name, i.origin_group, l.key IS NOT NULL
         FROM notebooks n
         LEFT JOIN group_notebook_identity i ON i.local_id=n.id
         LEFT JOIN group_notebook_identity_stage s ON s.local_id=n.id
         LEFT JOIN meta l ON l.key=?2 || n.id
         WHERE n.id=?1",
    )?;
    let mut entries = tx.prepare(
        "SELECT e.id, e.rev, e.private, o.origin_group,
                length(CAST(coalesce(e.title,'') || coalesce(e.body,'') || coalesce(e.values_json,'') ||
                    e.occurred_at || coalesce(e.place_label,'') || coalesce(e.place_key,'') ||
                    coalesce(e.extra_props,'') || coalesce(e.app_props,'') AS BLOB))
         FROM entries e LEFT JOIN group_notebook_entry_origin o ON o.local_id=e.id
         WHERE e.notebook_id=?1 AND e.draft=0 ORDER BY e.id",
    )?;
    let mut photos =
        tx.prepare("SELECT id FROM attachments WHERE entry_id=?1 AND kind='photo' ORDER BY id")?;
    let photo_dir = path.with_file_name("photos");
    let mut result = Vec::new();
    for book in all_notebooks(&tx)? {
        if tracks::is_book(&tx, &book.id)? {
            continue;
        }
        let (id, display, stored, origin, linked_origin): (
            Option<String>,
            Option<String>,
            Option<String>,
            Option<String>,
            bool,
        ) = identity.query_row([book.id.as_str(), LINKED_NOTEBOOK_ORIGIN], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
        })?;
        let definition_bytes = book.def.to_json().to_string().len() as u64;
        let name = display
            .filter(|_| stored.as_ref() == Some(&book.def.name))
            .unwrap_or(book.def.name);
        let mut book_entries = entries
            .query_map([&book.id], |row| {
                Ok(ShareEntry {
                    id: row.get(0)?,
                    revision: row.get(1)?,
                    private: row.get(2)?,
                    origin: row.get(3)?,
                    bytes: row.get::<_, i64>(4)?.max(0) as u64,
                    photos: Vec::new(),
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for entry in &mut book_entries {
            let ids = photos.query_map([&entry.id], |row| row.get::<_, String>(0))?;
            for id in ids {
                let id = id?;
                if !valid_id(&id) {
                    continue;
                }
                let metadata = std::fs::symlink_metadata(photo_dir.join(format!("{id}.jpg")))
                    .ok()
                    .filter(|metadata| metadata.is_file());
                let bytes = metadata.as_ref().map_or(0, std::fs::Metadata::len);
                entry.bytes = entry.bytes.saturating_add(bytes);
                let modified = metadata
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|t| (t.as_secs(), t.subsec_nanos()));
                entry.photos.push(SharePhoto {
                    id,
                    bytes,
                    modified,
                });
            }
        }
        result.push(ShareNotebook {
            id: id.unwrap_or_else(|| portable_uuid(&namespace, &book.id)),
            name,
            private: book.private,
            places: places.as_ref() == Some(&book.id),
            origin,
            linked_origin,
            definition_bytes,
            revision: book.rev,
            entries: book_entries,
        });
    }
    Ok(result)
}
