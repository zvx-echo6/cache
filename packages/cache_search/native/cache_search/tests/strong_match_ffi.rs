//! The strong-match gate: a library whose settings carry `strong_match_min` shows no results for a query whose best
//! cosine is under it, so the Ask `search` tool answers `No results found.`. At or above it, and with no value set,
//! the results are exactly as before. One small library is generated here; the query vectors are chosen so the cosines are known.


use cache_search::ffi::*;
use cache_search::handle::Handle;
use cache_search::library::{ensure_init, MANIFEST_FILE};
use edge::{
    Distance, EdgeConfig, EdgeShard, EdgeVectorParamsBuilder, PointInsertOperations, PointOperations, PointStruct,
    UpdateOperation,
};
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::path::{Path, PathBuf};

const DIMS: usize = 16;
const MODEL: &str = "test-model.gguf";
const NOW: &str = "2026-10-25T14:20:05-06:00";

fn take(p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_string();
    unsafe { cs_free_string(p) };
    Some(s)
}

fn cstr(s: &str) -> CString {
    CString::new(s).unwrap()
}

struct TempDir(PathBuf);
impl TempDir {
    fn new(name: &str) -> TempDir {
        let p = std::env::temp_dir().join(format!("cs-strongmatch-{}-{}", std::process::id(), name));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        TempDir(p)
    }
}
impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn axis(i: usize) -> Vec<f32> {
    let mut v = vec![0.0; DIMS];
    v[i] = 1.0;
    v
}

/// A unit vector with cosine `cos` to axis `a` and the rest on axis `b`.
fn mix(a: usize, cos: f32, b: usize) -> Vec<f32> {
    let mut v = vec![0.0; DIMS];
    v[a] = cos;
    v[b] = (1.0 - cos * cos).sqrt();
    v
}

fn build(dir: &Path, points: Vec<(u64, Vec<f32>, String)>) {
    ensure_init();
    let cfg = EdgeConfig::builder().vector("", EdgeVectorParamsBuilder::new(DIMS, Distance::Cosine).build()).build();
    let shard = EdgeShard::new(dir, cfg).unwrap();
    let list = points
        .into_iter()
        .map(|(id, v, title)| PointStruct::new(id, v, json!({"title": title, "content": format!("Text of {title}. More.")})).0)
        .collect();
    shard
        .update(UpdateOperation::PointOperation(PointOperations::UpsertPoints(PointInsertOperations::PointsList(list))))
        .unwrap();
    shard.flush().unwrap();
    drop(shard);
    let _ = std::fs::remove_file(dir.join(MANIFEST_FILE));
}

/// Query axes: 5 is a query the library matches well (ten points at cosine 0.8), 6 one it matches weakly (ten at cosine 0.4).
fn fixture(name: &str, strong_match_min: Option<f64>) -> (TempDir, *mut Handle) {
    let tmp = TempDir::new(name);
    let m = tmp.0.join("mine");
    let mut mp: Vec<(u64, Vec<f32>, String)> = (0..5).map(|i| (1 + i as u64, mix(5, 0.8, 8 + i), format!("Strong X{i}"))).collect();
    mp.extend((0..5).map(|i| (20 + i as u64, mix(6, 0.4, 8 + i), format!("Weak Y{i}"))));
    build(&m, mp);
    let mut settings = json!({"format":1,"library_id":"mine","title":"Mine","fields":{"title":"title","text":"content"},
        "embedding":{"vector":"","model":MODEL,"sha256":"x","dims":DIMS},"keyword_index":"auto"});
    if let Some(v) = strong_match_min {
        settings["strong_match_min"] = json!(v);
    }
    let src = json!({"kind":"library","path":m.to_str().unwrap(),"index_dir":"/nonexistent/idx","settings":settings});
    let cfg = json!({"sources":[src]});
    let h = unsafe { cs_open(cstr(&cfg.to_string()).as_ptr()) };
    assert!(!h.is_null());
    let t0 = std::time::Instant::now();
    loop {
        let v: Value = serde_json::from_str(&take(unsafe { cs_status(h) }).unwrap()).unwrap();
        if v["sources"].as_array().unwrap().iter().all(|s| s["opening"] == false) {
            break;
        }
        assert!(t0.elapsed().as_secs() < 60, "{v}");
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    (tmp, h)
}

fn tool_text(h: *mut Handle, axis_i: usize) -> String {
    let c = cs_conversation_new();
    let args = json!({"query":"zzqq", "query_vector":{"model":MODEL,"vector":axis(axis_i)}});
    let p = unsafe { cs_tool(h, c, cstr("search").as_ptr(), cstr(&args.to_string()).as_ptr(), cstr(NOW).as_ptr()) };
    let v: Value = serde_json::from_str(&take(p).expect("tool")).unwrap();
    unsafe { cs_conversation_free(c) };
    v["content"].as_str().unwrap().to_string()
}

#[test]
fn a_weak_match_gives_no_results_found_and_a_strong_match_is_unchanged() {
    let (_t0, h0) = fixture("control", None);
    let strong_before = tool_text(h0, 5);
    let weak_before = tool_text(h0, 6);
    unsafe { cs_close(h0) };
    assert_eq!(strong_before.lines().count(), 5, "{strong_before}");
    assert_eq!(weak_before.lines().count(), 5, "without a value the weak list is shown as before: {weak_before}");

    let (_t, h) = fixture("gated", Some(0.57));
    assert_eq!(tool_text(h, 5), strong_before, "a strong match is byte-for-byte the ungated text");
    assert_eq!(tool_text(h, 6), "No results found.");
    unsafe { cs_close(h) };
}

#[test]
fn a_cosine_over_the_value_is_strong_and_under_it_is_weak() {
    let (_t, h) = fixture("edge", Some(0.79));
    assert_eq!(tool_text(h, 5).lines().count(), 5);
    unsafe { cs_close(h) };
    let (_t, h) = fixture("edge-over", Some(0.81));
    assert_eq!(tool_text(h, 5), "No results found.");
    unsafe { cs_close(h) };
}
