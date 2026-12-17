//! Local bridge between the notebook store and the authenticated group
//! transport. No peer or browser dispatches these calls.

use super::*;
use crate::{
    circles::{notebooks::{valid_uuid, NotebookReceipt}, Circle, Kind},
    group_sync::{Asker, Operation, Refused, Resource},
};
use anyhow::ensure;
use cache_store::keys::Signature;
use std::{collections::BTreeSet, fs::File, io::Read};

const MAX_PAYLOAD: usize = 32 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
struct SignedNotebook {
    body: String,
    signature: String,
}

fn message(group: &GroupId, uuid: &str, restricted: bool, body: &str) -> Vec<u8> {
    let mut hash = blake3::Hasher::new();
    hash.update(b"Cache notebook group projection v1\0");
    hash.update(group);
    hash.update(uuid.as_bytes());
    hash.update(&[u8::from(restricted)]);
    hash.update(body.as_bytes());
    hash.finalize().as_bytes().to_vec()
}

fn checked_body(receipt: &NotebookReceipt, group: &GroupId) -> Result<String> {
    let mut bytes = Vec::new();
    File::open(&receipt.file)?.take((MAX_PAYLOAD * 2 + 2048) as u64).read_to_end(&mut bytes)?;
    let signed: SignedNotebook = serde_json::from_slice(&bytes)?;
    ensure!(signed.body.len() <= MAX_PAYLOAD, Refused);
    let author: PublicKey = receipt.author.parse()?;
    let signature = Signature::from_bytes(&unhex(&signed.signature)?);
    author.verify(&message(group, &receipt.uuid, receipt.restricted, &signed.body), &signature)?;
    Ok(signed.body)
}

fn string<'a>(args: &'a Value, key: &str) -> Result<&'a str> {
    args[key].as_str().ok_or_else(|| Refused.into())
}

fn entry_message(group: &GroupId, id: &str, row: &Value) -> Result<[u8; 32]> {
    ensure!(
        (1..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'),
        Refused
    );
    ensure!(valid_uuid(string(row, "origin")?), Refused);
    let mut content = row.clone();
    content.as_object_mut().ok_or(Refused)?.remove("signature");
    content.sort_all_objects();
    let mut hash = blake3::Hasher::new();
    hash.update(b"Cache notebook entry v2\0");
    hash.update(group);
    hash.update(id.as_bytes());
    hash.update(b"\0");
    hash.update(&serde_json::to_vec(&content)?);
    Ok(*hash.finalize().as_bytes())
}

fn verify_entry(group: &GroupId, id: &str, row: &Value) -> Result<()> {
    let author: PublicKey = string(row, "author")?.parse()?;
    let signature = Signature::from_bytes(&unhex(string(row, "signature")?)?);
    author.verify(&entry_message(group, id, row)?, &signature)?;
    Ok(())
}

pub(crate) fn call(inner: &Inner, method: &str, args: &Value) -> Result<Value> {
    if !inner.group_exchange || inner.stop.load(Ordering::Relaxed) {
        return if method == "group_notebook_status" { Ok(json!({"circles": []})) } else { Err(Refused.into()) };
    }
    if method == "group_notebook_status" {
        let saved = inner.groups.saved.lock().unwrap();
        let me = inner.device.public();
        let circles: Vec<_> = saved.groups.iter().filter(|g| !saved.off && g.chain.head().member(&me).is_some())
            .filter_map(|g| {
                let (selection, choices) = inner.circles.notebook_policy(Circle::group(g.id(), Kind::Notebooks))?;
                let member = g.chain.head().member(&me)?;
                Some(json!({
                    "group": hex(&g.id()), "generation": hex(&selection),
                    "roster": hex(&g.sync_generation()), "choices": choices,
                    "membership": format!("{}:{}", member.added_at, member.seniority),
                }))
            }).collect();
        return Ok(json!({"author": me.to_string(), "circles": circles}));
    }
    let group: GroupId = unhex(string(args, "group")?)?;
    let circle = Circle::group(group, Kind::Notebooks);
    if matches!(method, "group_notebook_inbox" | "group_notebook_check") {
        let request_selection = unhex::<16>(string(args, "generation")?)?;
        let request_roster = unhex::<16>(string(args, "roster")?)?;
        let delete_author = args.get("delete_author").map(|a| a.as_str().ok_or(Refused))
            .transpose()?.map(str::parse::<PublicKey>).transpose()?;
        let roster_current = || {
            let saved = inner.groups.saved.lock().unwrap();
            saved.get(&group).is_some_and(|g| g.sync_generation() == request_roster)
        };
        if !roster_current() {
            return Err(Refused.into());
        }
        let mut packages = Vec::new();
        for receipt in inner.circles.notebook_receipts(circle) {
            if receipt.generation.selection() != request_selection {
                continue;
            }
            let peer = receipt.author.parse()?;
            let allowed = || inner.authorize_group_sync(Asker::Member(peer), receipt.generation.request(),
                Operation::Receive(Resource::View), Some(receipt.generation)).is_ok();
            if method == "group_notebook_check" && (args["id"].as_str() != Some(&receipt.id)
                || args["revision"].as_u64() != Some(receipt.revision)
                || args["hash"].as_str() != Some(&receipt.hash))
            {
                continue;
            }
            if !allowed() || !roster_current() {
                continue;
            }
            // The check can run for each entry without rereading the body.
            // It only accepts a receipt from the current, fully installed view.
            if method == "group_notebook_check" {
                if let Some(author) = &delete_author {
                    let current = inner.groups.saved.lock().unwrap().get(&group)
                        .is_some_and(|g| g.sync_generation() == request_roster && g.chain.head().member(author).is_some());
                    if !current {
                        return Ok(json!({"allowed": false}));
                    }
                    let actor = inner.group_delete_actor(group, &author.to_string());
                    return Ok(json!({"allowed": true, "member_name": actor.member}));
                }
                return Ok(json!({"allowed": true}));
            }
            let Ok(body) = checked_body(&receipt, &group) else { continue };
            if !allowed() {
                continue;
            }
            let actor = inner.group_delete_actor(group, &receipt.author);
            packages.push(json!({
                "id": receipt.id, "revision": receipt.revision, "uuid": receipt.uuid,
                "hash": receipt.hash,
                "private": receipt.restricted,
                "author": receipt.author, "member_name": actor.member, "group_name": actor.group,
                "body": body, "media": receipt.media,
            }));
        }
        return if method == "group_notebook_check" { Ok(json!({"allowed": false})) } else { Ok(json!({"packages": packages})) };
    }
    let saved = inner.groups.saved.lock().unwrap();
    let me = inner.device.public();
    let g = saved.get(&group).filter(|g| !saved.off && g.chain.head().member(&me).is_some()).ok_or(Refused)?;
    if method == "group_notebook_select" {
        let choices: BTreeMap<String, bool> = serde_json::from_value(args["choices"].clone())?;
        let enabled = args["enabled"].as_bool().ok_or(Refused)?;
        inner.circles.set_notebook_policy(circle, enabled, choices)?;
        return Ok(json!({}));
    }
    let bound = unhex(string(args, "generation")?)?;
    ensure!(unhex::<16>(string(args, "roster")?)? == g.sync_generation(), Refused);
    match method {
        "group_notebook_sign_entries" | "group_notebook_verify_entries" => {
            let (selection, _) = inner.circles.notebook_policy(circle).ok_or(Refused)?;
            ensure!(selection == bound, Refused);
            let rows = args["entries"].as_object().ok_or(Refused)?;
            ensure!(serde_json::to_vec(rows)?.len() <= MAX_PAYLOAD, Refused);
            if method == "group_notebook_verify_entries" {
                let verified: Vec<_> = rows.iter()
                    .filter(|(id, row)| verify_entry(&group, id, row).is_ok())
                    .map(|(id, _)| id).collect();
                return Ok(json!({"verified": verified}));
            }
            let origin = string(args, "uuid")?;
            let restricted = args["private"].as_bool().ok_or(Refused)?;
            let author = me.to_string();
            let mut signatures = BTreeMap::new();
            for (id, row) in rows {
                ensure!(
                    string(row, "author")? == author && string(row, "origin")? == origin
                        && row["restricted"].as_bool() == Some(restricted) && row.get("signature").is_none(),
                    Refused
                );
                let signature = inner.device.sign(&entry_message(&group, id, row)?);
                signatures.insert(id, hex(&signature.to_bytes()));
            }
            return Ok(json!({"signatures": signatures}));
        }
        "group_notebook_publish" => {
            let book = string(args, "uuid")?;
            let body = string(args, "body")?;
            ensure!(valid_uuid(book) && body.len() <= MAX_PAYLOAD, Refused);
            let photos: BTreeMap<String, PathBuf> = serde_json::from_value(args["media"].clone())?;
            let restricted = args["private"].as_bool() == Some(true);
            let signature = hex(&inner.device.sign(&message(&group, book, restricted, body)).to_bytes());
            let signed = serde_json::to_vec(&SignedNotebook { body: body.to_owned(), signature })?;
            inner.circles.publish_notebook(circle, book, bound, restricted, &signed, &photos)?;
        }
        "group_notebook_restrict" => {
            let keep: BTreeSet<String> = serde_json::from_value(args["keep"].clone())?;
            inner.circles.restrict_notebook_offers(circle, bound, &keep, args["complete"].as_bool() == Some(true))?;
        }
        "group_notebook_aliases" => {
            let aliases = serde_json::from_value(args["aliases"].clone())?;
            inner.circles.set_notebook_aliases(circle, bound, aliases)?;
        }
        _ => bail!(Refused),
    }
    Ok(json!({}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_store::keys::SecretKey;

    #[test]
    fn relayed_entry_proof_binds_the_original_author_stamp_content_and_scope() {
        let author = SecretKey::generate();
        let group = [2; 16];
        let mut row = json!({
            "author": author.public().to_string(), "origin": "109397e5-8148-4c1f-969c-99417ad967c1",
            "at": 100, "restricted": false, "fields": [], "data": {"title": "Original"}
        });
        row["signature"] = json!(hex(&author.sign(&entry_message(&group, "note", &row).unwrap()).to_bytes()));
        assert!(verify_entry(&group, "note", &row).is_ok());
        for (key, value) in [
            ("at", json!(101)),
            ("data", json!({"title": "Replacement"})),
            ("author", json!(SecretKey::generate().public().to_string())),
            ("restricted", json!(true)),
            ("origin", json!("119397e5-8148-4c1f-969c-99417ad967c1")),
        ] {
            let mut changed = row.clone();
            changed[key] = value;
            assert!(verify_entry(&group, "note", &changed).is_err(), "{key}");
        }
        assert!(verify_entry(&group, "other-note", &row).is_err());
        assert!(verify_entry(&[3; 16], "note", &row).is_err());
    }
}
