#![allow(dead_code)]

use cache_store::{keys::PublicKey, Hash};
use cache_sync::{
    circles::{Circle, Folder, GroupPublication, ItemId, Kind, Manifest, ManifestFile, Selection},
    group_serving::{PageOptions, Query, Record, Reply, ViewRevision, WindowRequest},
    group_sync::{Compatibility, Request},
    index::{Entry, Ver}, Config, SyncEngine,
};
use serde_json::{json, Value};
use std::{path::Path, time::{Duration, SystemTime}};

use crate::common::{call, wait};

pub fn engine(dir: &Path, name: &str, port: u16, provider: bool, exchange: bool) -> SyncEngine {
    std::fs::create_dir_all(dir).unwrap();
    std::fs::write(dir.join("no-group-auto"), b"").unwrap();
    let addr = format!("127.0.0.1:{port}");
    configured_engine(dir, name, json!({
        "group_exchange":exchange,
        "rns_interfaces":{
            "tcp_listen":provider.then_some(&addr), "tcp_connect":(!provider).then_some(&addr),
            "ingress_control":false
        },
        "interval_secs":3600,
    }))
}

pub fn auto_engine(dir: &Path, name: &str, hub: &str) -> SyncEngine {
    configured_engine(dir, name, json!({
        "rns_interfaces":{"tcp_connect":hub, "ingress_control":false}
    }))
}

pub fn configured_engine(dir: &Path, name: &str, extra: Value) -> SyncEngine {
    std::fs::create_dir_all(dir).unwrap();
    std::fs::write(dir.join("group-approvals-lax"), b"").unwrap();
    std::fs::write(dir.join("trace-group-transfer"), b"").unwrap();
    let mut config = json!({
        "dir":dir, "name":name, "reticulum":true, "group_exchange":true,
        "interval_secs":5, "safety_secs":3600, "reserve_bytes":0, "bulk":[]
    });
    config.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    let cfg: Config = serde_json::from_value(config).unwrap();
    SyncEngine::open(cfg).unwrap()
}

pub const ENTRY_ID: &str = "461028ae0fecde36abf157ecf9522cd9";

pub fn entry_engine(dir: &Path, name: &str, port: u16, cap: u64, metered: bool, bulk: &[&str]) -> SyncEngine {
    std::fs::create_dir_all(dir).unwrap();
    let entry = json!([{"id":ENTRY_ID,"host":"127.0.0.1","port":port,"on":true,
        "private":false,"cap_bytes":cap,"t":1_790_000_000_000u64,"dev":"fixture"}]);
    std::fs::write(dir.join("entry_points.json"), entry.to_string()).unwrap();
    let engine = configured_engine(dir, name, json!({"metered":metered,"bulk":bulk,"rns_interfaces":{"ingress_control":false}}));
    wait("the group entry point connects", 40, || {
        call(&engine, "entry_points", json!({}))["entries"].as_array().unwrap().iter()
            .any(|row| row["id"] == ENTRY_ID && row["status"] == "connected")
    });
    engine
}

pub fn installed(engine: &SyncEngine, kind: Kind, folder: Folder, file: &str) -> Vec<(ItemId, Vec<u8>)> {
    engine.circles().items(kind).into_keys().filter_map(|id| {
        let path = engine.circles().file_path(&id, folder, file)?;
        Some((id, std::fs::read(path).ok()?))
    }).collect()
}

pub fn item_status(engine: &SyncEngine, id: &ItemId) -> Value {
    let key = serde_json::to_value(id).unwrap();
    call(engine, "group_item_status", json!({}))["items"][key.as_str().unwrap()].clone()
}

pub fn key(engine: &SyncEngine) -> PublicKey {
    call(engine, "status", json!({}))["id"].as_str().unwrap().parse().unwrap()
}

pub fn link(provider: &SyncEngine, client: &SyncEngine) {
    let code = call(provider, "link_code", json!({}));
    call(client, "link", json!({"code":code["code"]}));
    let client = key(client).to_string();
    wait("the provider has the linked identity", 30, || {
        call(provider, "status", json!({}))["peers"].as_array().unwrap().iter().any(|row| row["id"] == client)
    });
}

pub fn group(provider: &SyncEngine, name: &str) -> [u8; 16] {
    let row = call(provider, "group_create", json!({"name":name}));
    data_encoding::HEXLOWER.decode(row["group"].as_str().unwrap().as_bytes()).unwrap().try_into().unwrap()
}

pub fn join(provider: &SyncEngine, client: &SyncEngine, group: [u8; 16], linked: bool) {
    let group = data_encoding::HEXLOWER.encode(&group);
    if linked {
        wait("the linked peer can be added", 45, || {
            provider.call("test_group_add_linked_now", &json!({"group":group,"peer":key(client)})).is_ok()
        });
    } else {
        let invite = call(provider, "group_invite_code", json!({"group":group}));
        let join = call(client, "group_join_code", json!({"code":invite["code"]}));
        let request = &join["request"];
        wait("the group invite request arrives", 30, || {
            call(provider, "group_join_requests", json!({}))["requests"].as_array().unwrap()
                .iter().any(|row| row["request"] == *request && row["state"] == "pending")
        });
        call(provider, "group_join_answer", json!({"request":request,"approve":true}));
        wait("group admission is complete", 60, || call(client, "group_join_status", json!({"request":request}))["state"] == "joined");
    }
}

pub fn scope(engine: &SyncEngine, group: [u8; 16], kind: Kind) -> Request {
    Request { circle: Circle::group(group, kind), head: engine.group_sync_status(group).unwrap().0, version: 1 }
}

pub fn enable(engine: &SyncEngine, scope: Request) {
    engine.circles().set_selection(scope.circle, Selection { enabled: true, ..Default::default() }).unwrap();
}

pub fn negotiate(provider: &SyncEngine, client: &SyncEngine, group: [u8; 16]) {
    let peer = key(provider);
    let client_key = key(client);
    wait("the two members negotiate protocol v1", 90, || {
        let compatible = Compatibility::Compatible { version: 1 };
        if client.probe_group_sync(group, peer) != compatible {
            return false;
        }
        let (head, members) = provider.group_sync_status(group).unwrap();
        client.group_sync_status(group).is_some_and(|(client_head, _)| client_head == head)
            && members.iter().any(|member| member.device == client_key && member.compatibility == compatible)
    });
}

pub fn summary(client: &SyncEngine, provider: PublicKey, request: Request) -> ViewRevision {
    let Reply::Summary(view) = ask(client, provider, request, Query::Summary).unwrap() else {
        panic!("expected a summary");
    };
    view
}

// Loopback fixtures may lose a Reticulum reply during link turnover. Reissue
// the same group request without treating a transport timeout as a refusal.
fn retry_unanswered<T>(mut ask: impl FnMut() -> anyhow::Result<T>) -> anyhow::Result<T> {
    for _ in 0..2 {
        match ask() {
            Err(error) if cache_rns::is_no_response(&error) => {
                eprintln!("Reticulum fixture reissuing an unanswered group request: {error}");
            }
            answer => return answer,
        }
    }
    ask()
}

pub fn ask(client: &SyncEngine, provider: PublicKey, request: Request, query: Query) -> anyhow::Result<Reply> {
    retry_unanswered(|| client.group_data_request(provider, request, query.clone()))
}

pub fn list(client: &SyncEngine, provider: PublicKey, request: Request, max: Option<usize>, inline: bool) -> anyhow::Result<(ViewRevision, Vec<Record>)> {
    retry_unanswered(|| client.group_data_list(provider, request, max, inline))
}

pub fn window(record: &cache_sync::group_serving::Record) -> WindowRequest {
    WindowRequest {
        publication: record.publication.clone(),
        revision: record.revision,
        file: record.file.clone().unwrap(),
        start_chunk: 0,
        end_chunk: 1,
    }
}

pub fn first_page() -> PageOptions {
    PageOptions { max: Some(1), inline: true, ..Default::default() }
}

pub fn put(path: &Path, contents: &[u8]) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, contents).unwrap();
    std::fs::File::open(path).unwrap().set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
}

pub fn seal_index(root: &Path, kind: &str, source: &str, build: &str, contents: &[u8]) -> String {
    seal_index_at(root, kind, source, build, "2026-12-18T00:00:00Z", contents)
}

pub fn seal_index_at(root: &Path, kind: &str, source: &str, build: &str, created: &str, contents: &[u8]) -> String {
    let prefix = format!("{kind}/{}/snap/{build}", cache_snapshot::encode_source_id(source));
    let data = root.join(&prefix).join("segment");
    put(&data, contents);
    let (sha256, size) = cache_snapshot::hash_file(&data).unwrap();
    put(&root.join(&prefix).join("manifest.json"), &serde_json::to_vec(&json!({
        "kind": kind, "source_id": source, "format": 1, "tantivy": "", "core": "fixture",
        "created": created, "tile_schema":cache_places::schema::TILE_SCHEMA,
        "files": [{"path": "segment", "sha256": sha256, "size": size}]
    })).unwrap());
    prefix
}

pub fn admit_model(provider: &SyncEngine, circle: Circle, publisher: PublicKey, name: &str, bytes: &[u8]) -> ItemId {
    let stage = provider.circles().begin_import().unwrap();
    put(&stage.path().join("models").join(name), bytes);
    provider.circles().admit_group_item(
        stage,
        GroupPublication { circle, publisher: publisher.to_string(), item: name.into() },
        Manifest {
            files: vec![ManifestFile {
                folder: Folder::Models,
                path: name.into(),
                entry: Entry {
                    hash: Hash::from(blake3::hash(bytes)).to_hex(),
                    size: bytes.len() as u64,
                    deleted: false,
                    ver: Ver { at: 1, by: publisher.to_string() },
                    hist: Vec::new(),
                    ctr: 0,
                },
            }],
            ..Default::default()
        },
    ).unwrap()
}

pub fn raw_scope(request: Request) -> Value {
    let cache_sync::circles::Audience::Group(group) = request.circle.audience else { panic!("expected group") };
    json!({
        "group_id":data_encoding::HEXLOWER.encode(&group), "kind": request.circle.kind, "version": request.version,
        "roster_version":request.head.version, "roster_hash":data_encoding::HEXLOWER.encode(&request.head.hash),
        "key_epoch":request.head.key_epoch
    })
}

pub fn raw(client: &SyncEngine, provider: PublicKey, path: &str, body: Value) -> Value {
    call(client, "test_group_raw", json!({"peer":provider,"path":path,"body":body}))
}

pub fn raw_window(
    client: &SyncEngine,
    provider: PublicKey,
    request: Request,
    view: ViewRevision,
    file: &WindowRequest,
) -> Value {
    let mut body = raw_scope(request);
    body["epoch"] = json!(view.epoch);
    body["fp"] = json!(view.fp);
    body["view_revision"] = json!(view.revision);
    body["window"] = json!(file);
    raw(client, provider, cache_sync::group_serving::WINDOW, body)
}
