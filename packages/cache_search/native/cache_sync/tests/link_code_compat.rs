//! Link codes after iroh was removed: a device with Reticulum shows a short code (never a `CACHE1-` one), and a `CACHE1-` code from
//! an older Cache is refused with a plain message, not a crash.
#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use common::*;
use serde_json::json;

#[test]
fn a_device_with_reticulum_shows_a_short_code() {
    let tmp = tempfile::tempdir().unwrap();
    let port = free_port();
    let a = engine(&tmp.path().join("a"), "Desk", Some(port), None);
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    assert!(code.starts_with("CACHE-") && !code.starts_with("CACHE1-"), "{code}");
    a.close();
}

#[test]
fn a_cache1_code_from_an_older_cache_is_refused_plainly() {
    let tmp = tempfile::tempdir().unwrap();
    let port = free_port();
    let b = engine(&tmp.path().join("b"), "Phone", None, Some(port));
    // What an older Cache showed: CACHE1- and base32 of its address, token and name.
    let old = format!("CACHE1-{}", data_encoding::BASE32_NOPAD.encode(br#"{"a":{"id":"00","addrs":[]},"t":"TOK","n":"Desk"}"#));
    let err = b.call("link", &json!({"code": old})).unwrap_err();
    assert_eq!(err.to_string(), "This link code is from an older Cache; ask for a new one");
    assert_eq!(cache_sync::error_kind(&err), Some("link_code_older"));
    assert_eq!(call(&b, "status", json!({}))["peers"].as_array().unwrap().len(), 0);
    b.close();
}
