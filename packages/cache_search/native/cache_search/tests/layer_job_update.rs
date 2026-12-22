//! A `layer_download` job asked to update (or carry on) an area names the area and no shape. 1.0.27 checked the shape of the
//! request as asked, so every update failed at once with "a download needs \"bbox\" ... or \"polygon\" ..." (the raw text then
//! showed on the phone when Update was tapped on a region). The job now takes the stored area's shape first.

use cache_search::job::Job;
use serde_json::json;

fn scratch(name: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("cs-layer-job-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn an_update_of_a_stored_area_starts() {
    let dir = scratch("update");
    let cfg = json!({"dir": dir.join("layers").to_string_lossy(), "defs_dirs": [], "catalogue_urls": [], "cache_max_bytes": 1 << 20, "online": false});
    let layers = cache_layers::Layers::new(serde_json::from_value(cfg.clone()).unwrap()).unwrap();
    let inner = &layers.inner;
    inner
        .save_user_def(
            &json!({
                "format": 1, "id": "base", "title": "base", "kind": "vector", "transform": "as_is",
                "source": {"type": "xyz", "url": "http://127.0.0.1:1/{z}/{x}/{y}", "minzoom": 0, "maxzoom": 12, "tile_format": "mvt"},
                "attribution": "test", "license": "test", "update": {"version": "2"}, "offline": {"allowed": true}
            })
            .to_string(),
        )
        .unwrap();
    // An area as a download leaves it (the meta of run_download).
    let store = inner.store_create("base").unwrap();
    store
        .put_area("r1", "complete", &json!({"id": "r1", "name": "Idaho", "layer": "base", "bbox": [-117.25, 41.98, -111.04, 49.0], "polygon": null, "minzoom": 0, "maxzoom": 6, "version": "1", "tiles_requested": 10, "source": "x"}))
        .unwrap();
    drop(store);
    drop(inner);

    let update = json!({"layers": cfg, "layer": "base", "area": "r1", "update": true}).to_string();
    let job = Job::start("layer_download", &update);
    assert!(job.is_ok(), "an update names only the area: {:?}", job.err().map(|e| e.to_string()));
    job.unwrap().cancel();

    // An area that does not exist is still refused, in the core's words for it (not the shape message).
    let missing = json!({"layers": cfg, "layer": "base", "area": "nope", "update": true}).to_string();
    let e = Job::start("layer_download", &missing).err().expect("no such area").to_string();
    assert!(!e.contains("needs \"bbox\""), "{e}");

    // A request with neither an area nor a shape is still a bad request.
    let bad = json!({"layers": cfg, "layer": "base"}).to_string();
    assert!(Job::start("layer_download", &bad).is_err());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_layer_job_waits_for_policy_before_it_plans_or_transfers() {
    let dir = scratch("policy");
    let cfg = json!({"dir":dir.join("layers"),"catalogue_urls":[],"online":false});
    let layers = cache_layers::Layers::new(serde_json::from_value(cfg.clone()).unwrap()).unwrap();
    layers.inner.save_user_def(&json!({
        "format":1,"id":"elevation","title":"Terrain","kind":"elevation","transform":"as_is",
        "source":{"type":"xyz","url":"http://127.0.0.1:1/{z}/{x}/{y}","minzoom":0,"maxzoom":12,"tile_format":"png","encoding":"terrarium"},
        "offline":{"allowed":true}
    }).to_string()).unwrap();
    let req = json!({"layers":cfg,"layer":"elevation","bbox":[-114.42,42.52,-114.4,42.54],
        "minzoom":12,"maxzoom":12,"start_paused":true}).to_string();
    let job = Job::start("layer_download", &req).unwrap();
    let status = || serde_json::from_str::<serde_json::Value>(&job.progress_json()).unwrap();
    assert_eq!(status()["paused"], true);
    std::thread::sleep(std::time::Duration::from_millis(75));
    assert_eq!(status()["state"], "running", "even offline planning must wait for permission");
    job.set_duty(r#"{"paused":false}"#).unwrap();
    for _ in 0..100 {
        if status()["state"] != "running" {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert_eq!(status()["error"]["code"], "offline");
    drop(job);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_layer_delete_job_removes_the_area_and_its_unshared_tiles() {
    let dir = scratch("delete");
    let cfg = json!({"dir":dir.join("layers"),"catalogue_urls":[],"online":false});
    let layers = cache_layers::Layers::new(serde_json::from_value(cfg.clone()).unwrap()).unwrap();
    layers.inner.save_user_def(&json!({
        "format":1,"id":"elevation","title":"Terrain","kind":"elevation","transform":"as_is",
        "source":{"type":"xyz","url":"http://127.0.0.1:1/{z}/{x}/{y}","minzoom":0,"maxzoom":12,"tile_format":"png","encoding":"terrarium"},
        "offline":{"allowed":true}
    }).to_string()).unwrap();
    let store = layers.inner.store_create("elevation").unwrap();
    store.put_area("installed", "complete", &json!({"bbox":[-1,-1,1,1],"minzoom":0,"maxzoom":0})).unwrap();
    store.put_batch(cache_layers::store::Table::Tiles, &[(0, 0, 0, vec![1, 2, 3])], "1").unwrap();

    let req = json!({"layers":cfg,"layer":"elevation","area":"installed"}).to_string();
    let job = Job::start("layer_delete", &req).unwrap();
    let mut status;
    let until = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        status = serde_json::from_str::<serde_json::Value>(&job.progress_json()).unwrap();
        if status["state"] != "running" || std::time::Instant::now() >= until {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert_eq!(status["state"], "done", "{status}");
    assert_eq!(status["result"]["removed"], json!(["installed"]));
    assert!(store.area("installed").unwrap().is_none());
    assert_eq!(store.tile_count(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}
