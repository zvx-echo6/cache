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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    history: Vec<Roster>,
}

fn message(group: &GroupId, uuid: &str, restricted: bool, body: &str, history: &[Roster]) -> Result<[u8; 32]> {
    let mut hash = blake3::Hasher::new();
    hash.update(b"Cache notebook group projection v2\0");
    hash.update(group);
    hash.update(uuid.as_bytes());
    hash.update(&[u8::from(restricted)]);
    hash.update(&(body.len() as u64).to_be_bytes());
    hash.update(body.as_bytes());
    hash.update(&serde_json::to_vec(history)?);
    Ok(*hash.finalize().as_bytes())
}

fn checked_body(receipt: &NotebookReceipt, group: &GroupId) -> Result<SignedNotebook> {
    let mut bytes = Vec::new();
    File::open(&receipt.file)?.take((MAX_PAYLOAD * 2 + 2048) as u64).read_to_end(&mut bytes)?;
    let signed: SignedNotebook = serde_json::from_slice(&bytes)?;
    ensure!(signed.body.len() <= MAX_PAYLOAD, Refused);
    let author: PublicKey = receipt.author.parse()?;
    let signature = Signature::from_bytes(&unhex(&signed.signature)?);
    author.verify(
        &message(group, &receipt.uuid, receipt.restricted, &signed.body, &signed.history)?,
        &signature,
    )?;
    Ok(signed)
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

fn verify_entry(
    group: &GroupId, id: &str, row: &Value, rosters: &BTreeMap<cache_groups::roster::Hash, &Roster>,
) -> Result<()> {
    let author: PublicKey = string(row, "author")?.parse()?;
    let checkpoint = unhex::<32>(string(row, "signed_roster")?)?;
    ensure!(rosters.get(&checkpoint).is_some_and(|r| r.member(&author).is_some()), Refused);
    let signature = Signature::from_bytes(&unhex(string(row, "signature")?)?);
    author.verify(&entry_message(group, id, row)?, &signature)?;
    Ok(())
}

/// A new member can start with a later invitation anchor. Walk back from that
/// trusted roster through exact signed predecessors carried by a notebook.
/// These rows prove authorship only and do not change the live group chain.
fn earlier_rosters(chain: &Chain, supplied: &[Roster]) -> Vec<Roster> {
    let mut next = &chain.rosters()[0];
    let proofs: BTreeMap<_, _> = supplied.iter().filter(|r| r.version < next.version)
        .map(|r| (r.hash(), r)).collect();
    let mut earlier = Vec::new();
    while next.version > 1 {
        let Some(&parent) = proofs.get(&next.parent) else { break };
        let parent_check = if parent.version == 1 { parent.verify(None) } else { parent.verify_alone() };
        if parent_check.is_err() || next.verify(Some(parent)).is_err() {
            break;
        }
        earlier.push(parent.clone());
        next = parent;
    }
    earlier.reverse();
    earlier
}

fn publication_history(chain: &Chain, supplied: &[Roster], body: &str) -> Vec<Roster> {
    let Ok(body) = serde_json::from_str::<Value>(body) else { return Vec::new() };
    let Some(rows) = body["entries"].as_object() else { return Vec::new() };
    let needed: BTreeSet<_> = rows.values().filter_map(|row| row["signed_roster"].as_str())
        .filter_map(|hash| unhex::<32>(hash).ok()).collect();
    if needed.is_empty() {
        return Vec::new();
    }
    let earlier = earlier_rosters(chain, supplied);
    earlier.iter().chain(chain.rosters())
        .skip_while(|r| !needed.contains(&r.hash()))
        .take_while(|r| r.version < chain.head().version)
        .cloned().collect()
}

pub(crate) fn call(inner: &Inner, method: &str, args: &Value) -> Result<Value> {
    if !inner.group_exchange || inner.stop.load(Ordering::Relaxed) {
        return if method == "group_notebook_status" { Ok(json!({"circles": []})) } else { Err(Refused.into()) };
    }
    if method == "group_notebook_status" {
        let saved = inner.groups.saved.lock().unwrap();
        let me = inner.device.public();
        let circles: Vec<_> = saved.groups.iter().filter(|g| !saved.sharing_off() && g.chain.head().member(&me).is_some())
            .filter_map(|g| {
                let policy = inner.circles.notebook_policy(Circle::group(g.id(), Kind::Notebooks))?;
                let member = g.chain.head().member(&me)?;
                Some(json!({
                    "group": hex(&g.id()), "generation": hex(&policy.generation),
                    "roster": hex(&g.sync_generation()), "choices": policy.choices, "public_choices": policy.public_choices,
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
        let entry_author = args.get("entry_author").map(|a| a.as_str().ok_or(Refused))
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
                if let Some(author) = &entry_author {
                    let actor = inner.group_delete_actor(group, &author.to_string());
                    return Ok(json!({"allowed": true, "member_name": actor.member}));
                }
                return Ok(json!({"allowed": true}));
            }
            let Ok(signed) = checked_body(&receipt, &group) else { continue };
            if !allowed() {
                continue;
            }
            let actor = inner.group_delete_actor(group, &receipt.author);
            packages.push(json!({
                "id": receipt.id, "revision": receipt.revision, "uuid": receipt.uuid,
                "hash": receipt.hash,
                "private": receipt.restricted,
                "author": receipt.author, "member_name": actor.member, "group_name": actor.group,
                "body": signed.body, "history": signed.history, "media": receipt.media,
            }));
        }
        return if method == "group_notebook_check" { Ok(json!({"allowed": false})) } else { Ok(json!({"packages": packages})) };
    }
    let saved = inner.groups.saved.lock().unwrap();
    let me = inner.device.public();
    let g = saved.get(&group).filter(|g| !saved.sharing_off() && g.chain.head().member(&me).is_some()).ok_or(Refused)?;
    #[cfg(all(feature = "test-hooks", debug_assertions))]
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
            let policy = inner.circles.notebook_policy(circle).ok_or(Refused)?;
            ensure!(policy.generation == bound, Refused);
            let rows = args["entries"].as_object().ok_or(Refused)?;
            ensure!(serde_json::to_vec(rows)?.len() <= MAX_PAYLOAD, Refused);
            if method == "group_notebook_verify_entries" {
                let history: Vec<Roster> = args.get("history").cloned().map(serde_json::from_value::<Vec<Roster>>)
                    .transpose()?.unwrap_or_default();
                let earlier = earlier_rosters(&g.chain, &history);
                let rosters = earlier.iter().chain(g.chain.rosters()).map(|r| (r.hash(), r)).collect();
                let verified: Vec<_> = rows.iter()
                    .filter(|(id, row)| verify_entry(&group, id, row, &rosters).is_ok())
                    .map(|(id, _)| id).collect();
                return Ok(json!({"verified": verified, "history": earlier}));
            }
            let origin = string(args, "uuid")?;
            let restricted = args["private"].as_bool().ok_or(Refused)?;
            let author = me.to_string();
            let checkpoint = hex(&g.chain.head().hash());
            let mut signatures = BTreeMap::new();
            for (id, row) in rows {
                ensure!(
                    string(row, "author")? == author && string(row, "origin")? == origin
                        && row["restricted"].as_bool() == Some(restricted)
                        && row.get("signature").is_none() && row.get("signed_roster").is_none(),
                    Refused
                );
                let mut authored = row.clone();
                authored["signed_roster"] = json!(&checkpoint);
                let signature = inner.device.sign(&entry_message(&group, id, &authored)?);
                signatures.insert(id, hex(&signature.to_bytes()));
            }
            return Ok(json!({"signatures": signatures, "signed_roster": checkpoint}));
        }
        "group_notebook_publish" => {
            let book = string(args, "uuid")?;
            let body = string(args, "body")?;
            ensure!(valid_uuid(book) && body.len() <= MAX_PAYLOAD, Refused);
            let supplied: Vec<Roster> = args.get("history").cloned().map(serde_json::from_value::<Vec<Roster>>)
                .transpose()?.unwrap_or_default();
            let history = publication_history(&g.chain, &supplied, body);
            ensure!(body.len() + serde_json::to_vec(&history)?.len() <= MAX_PAYLOAD, Refused);
            let photos: BTreeMap<String, PathBuf> = serde_json::from_value(args["media"].clone())?;
            let restricted = args["private"].as_bool() == Some(true);
            let signature = hex(&inner.device.sign(&message(&group, book, restricted, body, &history)?).to_bytes());
            let signed = serde_json::to_vec(&SignedNotebook { body: body.to_owned(), signature, history })?;
            inner.circles.publish_notebook(circle, book, bound, restricted, &signed, &photos)?;
            if !restricted && serde_json::from_str::<Value>(body).is_ok_and(|data| data["role"] == "saved_places") {
                inner.group_preferences.mark_places(group, book);
            }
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
        let roster = Roster::create(group, "Test", &author, [3; 64], 1);
        let rosters = BTreeMap::from([(roster.hash(), &roster)]);
        let mut row = json!({
            "author": author.public().to_string(), "origin": "109397e5-8148-4c1f-969c-99417ad967c1",
            "signed_roster": hex(&roster.hash()), "at": 100, "restricted": false,
            "fields": [], "data": {"title": "Original"}
        });
        row["signature"] = json!(hex(&author.sign(&entry_message(&group, "note", &row).unwrap()).to_bytes()));
        assert!(verify_entry(&group, "note", &row, &rosters).is_ok());
        for (key, value) in [
            ("at", json!(101)),
            ("data", json!({"title": "Replacement"})),
            ("author", json!(SecretKey::generate().public().to_string())),
            ("restricted", json!(true)),
            ("origin", json!("119397e5-8148-4c1f-969c-99417ad967c1")),
        ] {
            let mut changed = row.clone();
            changed[key] = value;
            assert!(verify_entry(&group, "note", &changed, &rosters).is_err(), "{key}");
        }
        assert!(verify_entry(&group, "other-note", &row, &rosters).is_err());
        assert!(verify_entry(&[3; 16], "note", &row, &rosters).is_err());
    }

    #[test]
    fn relay_accepts_membership_at_the_signed_roster() {
        let admin = SecretKey::generate();
        let member = SecretKey::generate();
        let stranger = SecretKey::generate();
        let group = [4; 16];
        let first = Roster::create(group, "Test group", &admin, [7; 64], 1);
        let joined = first.next("Test group", 0, vec![
            first.members[0].clone(),
            Member::new(&member, [8; 64], false, 2, 1),
        ], &admin, 2);
        let removed = joined.next("Test group", 1, first.members.clone(), &admin, 3);
        let fork = first.next("Other branch", 0, joined.members.clone(), &admin, 2);
        let chain = Chain::new(removed.clone()).unwrap();
        let earlier = earlier_rosters(&chain, &[first.clone(), joined.clone()]);
        assert_eq!(earlier, [first, joined.clone()]);
        assert!(earlier_rosters(&chain, std::slice::from_ref(&fork)).is_empty());
        let rosters = earlier.iter().chain(chain.rosters()).map(|r| (r.hash(), r)).collect();
        let signed = |signer: &SecretKey, roster: &Roster, deleted: bool| {
            let mut row = json!({
                "author": signer.public().to_string(), "origin": "109397e5-8148-4c1f-969c-99417ad967c1",
                "signed_roster": hex(&roster.hash()), "at": 100, "restricted": false, "deleted": deleted,
            });
            row["signature"] = json!(hex(&signer.sign(&entry_message(&group, "note", &row).unwrap()).to_bytes()));
            row
        };
        for deleted in [false, true] {
            assert!(verify_entry(&group, "note", &signed(&member, &joined, deleted), &rosters).is_ok());
            assert!(verify_entry(&group, "note", &signed(&member, &removed, deleted), &rosters).is_err());
            assert!(verify_entry(&group, "note", &signed(&stranger, &joined, deleted), &rosters).is_err());
            assert!(verify_entry(&group, "note", &signed(&member, &fork, deleted), &rosters).is_err());
        }
    }

    #[test]
    fn a_signed_predecessor_must_also_be_valid_as_the_first_roster() {
        let admin = SecretKey::generate();
        let mut first = Roster::create([5; 16], "Test group", &admin, [9; 64], 1);
        first.parent = [1; 32];
        first.sig = admin.sign(&first.signing_bytes()).to_bytes();
        assert!(first.verify_alone().is_ok());
        let anchor = first.next("Test group", 0, first.members.clone(), &admin, 2);
        let chain = Chain::new(anchor).unwrap();
        assert!(earlier_rosters(&chain, &[first]).is_empty());
    }
}
