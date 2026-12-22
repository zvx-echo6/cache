//! Addresses, kind rows and the "no places" states over a merged database built from the fixture's tiles. The merge here is
//! a small stand-in written for these tests (the engine's own is `merged::merge_tile`); it lays the tiles out as
//! `MERGED_SCHEMA` says: merged ids, FTS, R-trees, vector refs and counts.

use cache_places::fixture::{fake_embed, fixture_tiles, write_fixture_common, write_fixture_pack, write_fixture_shard, FAKE_MODEL, FIXTURE_BUILD, FIXTURE_NOW};
use cache_places::map::{PersonalHit, SearchOpts};
use cache_places::schema::{merged_id, tile_id_l1, tile_path_l1, tile_rect_l1, MERGED_FORMAT_VERSION, MERGED_SCHEMA};
use cache_places::{tools, Geocoder, HitKind, PackGeocoder, PackSet, PlacesCfg, PlacesCore, PrepareAnswer};
use cache_tool::{NoSavedPlaces, ToolCtx, ToolOutput};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;

struct Tmp(PathBuf);
impl Tmp {
    fn new(name: &str) -> Tmp {
        let p = std::env::temp_dir().join(format!("cp-addr-{}-{}", std::process::id(), name));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        Tmp(p)
    }
}
impl Drop for Tmp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

const BURLEY: (f64, f64) = (42.5357, -113.7928);
const STANLEY: (f64, f64) = (44.2210, -114.9360);
const BOISE: (f64, f64) = (43.6150, -116.2023);

/// A merged database of the fixture's `tiles` (all of them when None) at `<dir>/merged.sqlite`.
fn merged(dir: &Path, tiles: Option<&[u32]>) -> PathBuf {
    let db = dir.join("merged.sqlite");
    let common = dir.join("common.sqlite");
    write_fixture_common(&common, FIXTURE_BUILD);
    let c = Connection::open(&db).unwrap();
    c.execute_batch(MERGED_SCHEMA).unwrap();
    c.execute("ATTACH ?1 AS cm", params![common.to_string_lossy()]).unwrap();
    c.execute_batch(
        "INSERT INTO meta SELECT key, value FROM cm.meta;
         INSERT INTO categories(id, title, description, rules, sort) SELECT id, title, description, rules, sort FROM cm.categories;
         INSERT INTO kinds(id, label, description, category, rules, sort) SELECT id, label, description, category, rules, sort FROM cm.kinds;
         INSERT INTO states SELECT code, name, country FROM cm.states;
         INSERT INTO vectors(kind, ref, vec) SELECT kind, ref, vec FROM cm.vectors;
         DETACH cm;",
    )
    .unwrap();
    let all = fixture_tiles();
    let tiles = tiles.unwrap_or(&all);
    let mut bbox = [f64::MAX, f64::MAX, f64::MIN, f64::MIN];
    for &t in tiles {
        let r = tile_rect_l1(t);
        bbox = [bbox[0].min(r[1]), bbox[1].min(r[0]), bbox[2].max(r[3]), bbox[3].max(r[2])];
        let shard = dir.join(format!("{t}.sqlite"));
        write_fixture_shard(&shard, t, FIXTURE_BUILD);
        c.execute("ATTACH ?1 AS t", params![shard.to_string_lossy()]).unwrap();
        let base = merged_id(t, 0);
        let run = |sql: &str| {
            c.execute(sql, params![base]).unwrap_or_else(|e| panic!("{sql}: {e}"));
        };
        run("INSERT INTO places(id, name, category, kind, kind_id, lat, lon, street, locality, county, state, country, phone, hours, website, \
             wikidata_id, wikipedia_title, wikivoyage_title, summary, brand_wikidata, matched_source_id, source, source_id, confidence) \
             SELECT ?1 + id, name, category, kind, kind_id, lat, lon, street, locality, county, state, country, phone, hours, website, \
             wikidata_id, wikipedia_title, wikivoyage_title, summary, brand_wikidata, matched_source_id, source, source_id, confidence FROM t.places");
        run("INSERT INTO places_rt SELECT ?1 + id, lat, lat, lon, lon FROM t.places");
        run("INSERT INTO places_fts(rowid, name, alt_names) SELECT ?1 + id, name, alt_names FROM t.places WHERE name IS NOT NULL");
        run("INSERT INTO localities(id, name, kind, lat, lon, population, county, state, country, wikidata_id, wikipedia_title, wikivoyage_title, summary, source_id) \
             SELECT ?1 + id, name, kind, lat, lon, population, county, state, country, wikidata_id, wikipedia_title, wikivoyage_title, summary, source_id FROM t.localities");
        run("INSERT INTO localities_rt SELECT ?1 + id, lat, lat, lon, lon FROM t.localities");
        run("INSERT INTO localities_fts(rowid, name, alt_names) SELECT ?1 + id, name, alt_names FROM t.localities");
        c.execute(
            "INSERT INTO localities_ctx(id, tile, name, kind, lat, lon, population, state, country, source_id) \
             SELECT ?1 + id, ?2, name, kind, lat, lon, population, state, country, source_id FROM t.localities_ctx",
            params![base, t],
        )
        .unwrap();
        run("INSERT INTO addr_streets(id, uid, street, street_expanded, locality, postal_city, postcode, state, country, lat, lon, \
             min_lat, max_lat, min_lon, max_lon, n, numbers) SELECT ?1 + id, uid, street, street_expanded, locality, postal_city, postcode, state, \
             country, lat, lon, min_lat, max_lat, min_lon, max_lon, n, numbers FROM t.addr_streets");
        run("INSERT INTO addr_rt SELECT ?1 + id, min_lat, max_lat, min_lon, max_lon FROM t.addr_streets");
        run("INSERT INTO addr_fts(rowid, street, street_expanded) SELECT ?1 + id, street, street_expanded FROM t.addr_streets");
        run("INSERT INTO vectors(kind, ref, vec) SELECT kind, CAST(?1 + ref AS TEXT), vec FROM t.vectors");
        c.execute("INSERT INTO tile_counts SELECT ?1, what, id, n FROM t.tile_counts", params![t]).unwrap();
        c.execute("INSERT INTO tiles VALUES (?1, ?2, 'sha', 0, 0)", params![t, tile_path_l1(t)]).unwrap();
        c.execute("DETACH t", []).unwrap();
    }
    c.execute_batch(
        "UPDATE categories SET place_count = COALESCE((SELECT SUM(n) FROM tile_counts WHERE what = 'category' AND id = categories.id), 0);
         UPDATE kinds SET place_count = COALESCE((SELECT SUM(n) FROM tile_counts WHERE what = 'kind' AND id = kinds.id), 0);",
    )
    .unwrap();
    if tiles.is_empty() {
        bbox = [0.0, 0.0, 0.0, 0.0];
    }
    for (k, v) in [
        ("format_version", MERGED_FORMAT_VERSION.to_string()),
        ("kind", "merged".into()),
        ("region_id", "device".into()),
        ("region_name", "Test".into()),
        ("min_lat", bbox[0].to_string()),
        ("min_lon", bbox[1].to_string()),
        ("max_lat", bbox[2].to_string()),
        ("max_lon", bbox[3].to_string()),
    ] {
        c.execute("INSERT OR REPLACE INTO meta(key, value) VALUES (?1, ?2)", params![k, v]).unwrap();
    }
    db
}

fn geo(db: &Path) -> PackGeocoder {
    PackGeocoder::new(Arc::new(PackSet::new(vec![db.to_path_buf()], None)))
}

fn core(db: &Path) -> PlacesCore {
    PlacesCore::new(&PlacesCfg { packs: vec![db.to_string_lossy().into_owned()], merged_dir: None, elevation_pmtiles: None })
}

fn search(c: &PlacesCore, q: &str, opts: SearchOpts) -> Value {
    c.search(q, &opts, None).unwrap()
}

fn near(p: (f64, f64)) -> SearchOpts {
    SearchOpts { near: Some(p), ..Default::default() }
}

#[test]
fn street_only_map_rows_join_tiles_and_keep_house_number_search() {
    let t = Tmp::new("street-only");
    let db = merged(&t.0, None);
    let c = PlacesCore::new(&PlacesCfg { packs: vec![db.to_string_lossy().into_owned()], merged_dir: None, elevation_pmtiles: None });
    let with_streets = || SearchOpts { map_items: true, meaning: false, ..near(BURLEY) };
    let mut elapsed = Vec::new();
    for q in ["Baseline Rd", "Baseline Road", "Baseline R", "Baseline Rd, Burley", "Baseline Rd Burley"].into_iter().cycle().take(100) {
        let start = std::time::Instant::now();
        let v = search(&c, q, with_streets());
        elapsed.push(start.elapsed());
        let rows: Vec<_> = v["results"].as_array().unwrap().iter().filter(|r| r["type"] == "street").collect();
        assert_eq!(rows.len(), 1, "{q}: {v}");
        assert_eq!(rows[0]["name"], "Baseline Rd");
        assert_eq!(rows[0]["address"], "Burley, ID, 83318");
        let b = rows[0]["bbox"].as_array().unwrap();
        assert!(b[1].as_f64().unwrap() < -113.0 && b[3].as_f64().unwrap() > -113.0, "{v}");
        assert!((rows[0]["lon"].as_f64().unwrap() + 113.0).abs() < 0.001, "{v}");
    }
    elapsed.sort_unstable();
    eprintln!("Street keyword answer, 100 calls, p95 {:.3} ms", elapsed[94].as_secs_f64() * 1000.0);
    let old = search(&c, "Baseline Rd", near(BURLEY));
    assert!(!old["results"].as_array().unwrap().iter().any(|r| r["type"] == "street"));
    let address = search(&c, "2040 Baseline Rd", with_streets());
    assert_eq!(address["results"][0]["type"], "address", "{address}");
}

#[test]
fn street_names_compete_on_a_full_page() {
    let t = Tmp::new("street-crowded");
    let db = merged(&t.0, None);
    let conn = Connection::open(&db).unwrap();
    for id in 100..114 {
        let name = format!("Overland Ave Market {id}");
        conn.execute(
            "INSERT INTO places(id,name,kind,lat,lon,locality,state,source,source_id) VALUES (?1,?2,'shop',42.54,-113.787,'Burley','ID','osm',?2)",
            params![id, name],
        ).unwrap();
        conn.execute("INSERT INTO places_fts(rowid,name) VALUES (?1,?2)", params![id, name]).unwrap();
    }
    drop(conn);
    let c = PlacesCore::new(&PlacesCfg { packs: vec![db.to_string_lossy().into_owned()], merged_dir: None, elevation_pmtiles: None });
    let plain = search(&c, "Overland Ave", SearchOpts { meaning: false, ..near(BURLEY) });
    assert!(plain["results"].as_array().unwrap().len() >= 10, "{plain}");
    let opts = SearchOpts { map_items: true, meaning: false, ..near(BURLEY) };
    let v = search(&c, "Overland Ave", opts);
    assert!(v["results"].as_array().unwrap().iter().any(|row| row["type"] == "street"), "{v}");
}

#[test]
fn a_chain_name_leaves_room_for_the_personal_pin_and_the_street() {
    let t = Tmp::new("chain-name");
    let db = merged(&t.0, None);
    let conn = Connection::open(&db).unwrap();
    for index in 0..12 {
        let id = 100 + index;
        let lon = BURLEY.1 + 0.025 * (index + 1) as f64;
        conn.execute(
            "INSERT INTO places(id,name,kind,lat,lon,locality,state,source,source_id)
             VALUES (?1,'Maverik','shop',?2,?3,'Burley','ID','osm',?1)",
            params![id, BURLEY.0, lon],
        ).unwrap();
        conn.execute("INSERT INTO places_fts(rowid,name) VALUES (?1,'Maverik')", [id]).unwrap();
    }
    conn.execute_batch(
        "INSERT INTO addr_streets(id, uid, street, locality, state, lat, lon, min_lat, max_lat, min_lon, max_lon, n, numbers)
         SELECT 99, 'maverik-street', 'Maverik', 'Burley', 'ID', 42.5357, -113.7928, 42.5357, 42.5357, -113.794, -113.791, n, numbers
         FROM addr_streets LIMIT 1;
         INSERT INTO addr_fts(rowid, street) VALUES (99, 'Maverik');",
    ).unwrap();
    drop(conn);
    let opts = SearchOpts { map_items: true, meaning: false, ..near(BURLEY) };
    let core = core(&db);
    assert_eq!(core.geo.forward("Maverik", Some(BURLEY), 12).len(), 12);
    let answer = core.search_with_personal("Maverik", &opts, None, |_, _| vec![PersonalHit {
        key: "entry:mine".into(), kind: "entry", name: "Maverik meetup".into(), detail: "My pins".into(),
        lat: BURLEY.0, lon: BURLEY.1, hidden: false, bbox: None, pin_color: None, name_rank: 2,
    }]).unwrap();
    let rows = answer["results"].as_array().unwrap();
    assert_eq!(rows[0]["id"], "entry:mine", "{answer}");
    assert!(rows[1..4].iter().all(|row| row["type"] == "place" && row["name"] == "Maverik"), "{answer}");
    for (offset, row) in rows[1..4].iter().enumerate() {
        let expected = BURLEY.1 + 0.025 * (offset + 1) as f64;
        assert!((row["lon"].as_f64().unwrap() - expected).abs() < 0.001, "{answer}");
    }
    assert_eq!(rows[4]["type"], "street", "{answer}");
}

#[test]
fn street_search_understands_a_multiword_town_without_a_comma() {
    let t = Tmp::new("street-town");
    let db = merged(&t.0, None);
    let conn = Connection::open(&db).unwrap();
    conn.execute_batch(
        "INSERT INTO addr_streets(id, uid, street, street_expanded, locality, postcode, state, lat, lon,
                                  min_lat, max_lat, min_lon, max_lon, n, numbers)
         SELECT 99, 'kimberly-fixture', 'Kimberly Rd', 'Kimberly Road', 'Twin Falls', '83301', 'ID',
                42.55, -114.45, 42.55, 42.55, -114.49, -114.41, n, numbers FROM addr_streets LIMIT 1;
         INSERT INTO addr_fts(rowid, street, street_expanded) VALUES (99, 'Kimberly Rd', 'Kimberly Road');",
    ).unwrap();
    drop(conn);
    let c = core(&db);
    let v = search(&c, "Kimberly Rd Twin Falls", SearchOpts { map_items: true, meaning: false, ..near(BURLEY) });
    let row = v["results"].as_array().unwrap().iter().find(|row| row["type"] == "street").unwrap_or_else(|| panic!("{v}"));
    assert_eq!(row["name"], "Kimberly Rd");
    assert_eq!(row["address"], "Twin Falls, ID, 83301");
}

#[test]
#[ignore = "Sherman performance fixture"]
fn common_street_word_timing_on_a_large_region() {
    let t = Tmp::new("common-street-word");
    let db = merged(&t.0, None);
    let conn = Connection::open(&db).unwrap();
    conn.execute_batch(
        "WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<120000)
         INSERT INTO addr_streets(id, uid, street, locality, state, lat, lon, min_lat, max_lat, min_lon, max_lon, n, numbers)
         SELECT n+1000, 'synthetic-'||n, (CASE WHEN n%2=0 THEN 'North ' ELSE 'Main ' END)||n||' Street', 'Burley', 'ID',
                42.5+(n%500)*0.001, -114+(n%300)*0.001, 42.5+(n%500)*0.001, 42.501+(n%500)*0.001,
                -114+(n%300)*0.001, -113.999+(n%300)*0.001, 0, X''
         FROM seq;
         INSERT INTO addr_rt SELECT id, min_lat, max_lat, min_lon, max_lon FROM addr_streets WHERE uid LIKE 'synthetic-%';
         INSERT INTO addr_fts(rowid, street) SELECT id, street FROM addr_streets WHERE uid LIKE 'synthetic-%';",
    ).unwrap();
    drop(conn);
    let c = core(&db);
    for word in ["north", "main"] {
        for meaning in [false, true] {
            let mut samples = Vec::new();
            let mut street_count = 0;
            for run in 0..32 {
                let start = std::time::Instant::now();
                let v = search(&c, word, SearchOpts { map_items: true, meaning, ..near(BURLEY) });
                if run >= 2 {
                    samples.push(start.elapsed());
                }
                street_count = v["results"].as_array().unwrap().iter().filter(|r| r["type"] == "street").count();
            }
            samples.sort_unstable();
            assert_eq!(street_count > 0, meaning, "{word}, meaning={meaning}");
            eprintln!("120,000 street rows, {word}, meaning={meaning}, street rows returned={street_count}, p95 {:.3} ms",
                samples[28].as_secs_f64() * 1000.0);
        }
    }
}

#[test]
fn the_merged_fixture_opens_as_a_pack() {
    let t = Tmp::new("open");
    let db = merged(&t.0, None);
    let set = PackSet::new(vec![db], None);
    let packs = set.current();
    assert_eq!(packs.len(), 1);
    assert_eq!(packs[0].format, 3);
    assert!(packs[0].has_addresses());
    assert_eq!(packs[0].category("pharmacy").unwrap().place_count, 3);
}

#[test]
fn an_exact_number_with_the_street_in_either_form() {
    let t = Tmp::new("exact");
    let g = geo(&merged(&t.0, None));
    // The data has "Overland Ave" (expanded "Overland Avenue") and "W 10TH ST" (expanded "WEST 10TH STREET").
    for q in ["1414 Overland Ave, Burley", "1414 Overland Avenue, Burley", "1414 overland ave, burley, id", "1414 Overland Av"] {
        let h = &g.forward(q, None, 5)[0];
        assert_eq!(h.kind, HitKind::Address, "{q}");
        assert_eq!(h.name, "1414 Overland Ave", "{q}");
        assert_eq!(h.label, "1414 Overland Ave, Burley, ID", "{q}");
        assert!(h.address.starts_with("addr:") && h.address.ends_with("/1414"), "{}", h.address);
        assert!((h.lat - 42.5390).abs() < 1e-6 && (h.lon + 113.7870).abs() < 1e-6, "{q}");
        assert!(!h.approximate && h.name_match == 100.0);
        assert_eq!((h.kind_id.as_deref(), h.kind_label.as_deref(), h.street.as_deref()), (Some("address"), Some("Address"), Some("Overland Ave")));
    }
    for q in ["200 W 10th St, Burley", "200 W 10th Street, Burley", "200 West 10th Street, Burley, Idaho", "200 W 10TH ST"] {
        let h = &g.forward(q, Some(BURLEY), 3)[0];
        assert_eq!((h.kind, h.name.as_str(), h.approximate), (HitKind::Address, "200 W 10TH ST", false), "{q}");
        assert!((h.lat - 42.5350).abs() < 1e-6 && (h.lon + 113.7930).abs() < 1e-6, "{q}");
    }
    // A lettered number, in any letter case.
    let h = &g.forward("1420a Overland Ave, Burley", None, 1)[0];
    assert_eq!((h.name.as_str(), h.approximate), ("1420A Overland Ave", false));
}

#[test]
fn a_street_name_many_towns_share_is_found_in_the_named_town_and_nearby() {
    let t = Tmp::new("common");
    let db = merged(&t.0, None);
    // 60 more Overland Avenues with the same numbers, far from Burley, ahead of Burley's in the index
    let c = Connection::open(&db).unwrap();
    for i in 1..=60i64 {
        let lat_off = 4.0 + i as f64 * 0.01;
        c.execute(
            "INSERT INTO addr_streets(id, uid, street, street_expanded, locality, postal_city, postcode, state, country, lat, lon, min_lat, max_lat, \
             min_lon, max_lon, n, numbers) SELECT ?1, uid || '-far' || ?1, street, street_expanded, 'Faraway', 'Faraway', '99999', state, country, \
             lat + ?2, lon, min_lat + ?2, max_lat + ?2, min_lon, max_lon, n, numbers FROM addr_streets WHERE street = 'Overland Ave' AND id > 1000 LIMIT 1",
            params![i, lat_off],
        )
        .unwrap();
        c.execute("INSERT INTO addr_rt SELECT id, min_lat, max_lat, min_lon, max_lon FROM addr_streets WHERE id = ?1", params![i]).unwrap();
        c.execute("INSERT INTO addr_fts(rowid, street, street_expanded) SELECT id, street, street_expanded FROM addr_streets WHERE id = ?1", params![i]).unwrap();
    }
    drop(c);
    let g = geo(&db);
    let h = &g.forward("1414 Overland Ave, Burley", None, 1)[0];
    assert_eq!((h.kind, h.label.as_str()), (HitKind::Address, "1414 Overland Ave, Burley, ID"));
    let h = &g.forward("1414 Overland Ave", Some(BURLEY), 1)[0];
    assert_eq!((h.kind, h.label.as_str()), (HitKind::Address, "1414 Overland Ave, Burley, ID"));
    assert!((h.lat - 42.5390).abs() < 1e-6);
    // the far ones are still addresses of their own town
    let h = &g.forward("1414 Overland Ave, Faraway", None, 1)[0];
    assert_eq!((h.kind, h.label.as_str()), (HitKind::Address, "1414 Overland Ave, Faraway, ID"));
}

#[test]
fn a_number_between_known_numbers_is_placed_on_its_side_of_the_street() {
    let t = Tmp::new("interp");
    let g = geo(&merged(&t.0, None));
    // Evens 1410 and 1414: 1412 is half way. Odds 1405 and 1415: 1407 is a fifth of the way.
    let h = &g.forward("1412 Overland Avenue, Burley", None, 1)[0];
    assert_eq!((h.kind, h.name.as_str(), h.approximate, h.name_match), (HitKind::Address, "1412 Overland Ave", true, 70.0));
    let lat1410 = 42.5300 + 410.0 / 500.0 * 0.02;
    assert!((h.lat - (lat1410 + 42.5390) / 2.0).abs() < 2e-6 && (h.lon + (113.7872 + 113.7870) / 2.0).abs() < 2e-6, "{} {}", h.lat, h.lon);
    let h = &g.forward("1407 Overland Ave, Burley", None, 1)[0];
    let (lo, hi) = (42.5300 + 400.0 / 500.0 * 0.02 + 0.0001, 42.5300 + 410.0 / 500.0 * 0.02 + 0.0001);
    assert!(h.approximate && (h.lat - (lo + 0.2 * (hi - lo))).abs() < 2e-6 && (h.lon + 113.7868).abs() < 1e-6, "{}", h.lat);
    // Beyond the last number there is nothing to place it between: no address, the name search runs instead.
    assert!(g.forward("9999 Overland Ave, Burley", None, 3).iter().all(|h| h.kind != HitKind::Address));
}

#[test]
fn a_street_cut_by_a_tile_edge_is_one_street() {
    let t = Tmp::new("edge");
    let db = merged(&t.0, None);
    let set = PackSet::new(vec![db.clone()], None);
    let packs = set.current();
    let p = &packs[0];
    assert_eq!(p.fts_streets("\"baseline\"", 10).unwrap().len(), 2, "two rows, one per tile");
    let g = geo(&db);
    // 2040 is west of 113 W, 2050 east of it: 2044 lies between the two rows.
    let h = &g.forward("2044 Baseline Rd, Burley", None, 3)[0];
    assert!(h.kind == HitKind::Address && h.approximate, "{h:?}");
    assert!(h.lon > -113.002 && h.lon < -113.0, "{}", h.lon);
    // The two rows give one result, not one per tile.
    assert_eq!(g.forward("2050 Baseline Road, Burley", None, 5).iter().filter(|h| h.kind == HitKind::Address).count(), 1);
}

#[test]
fn the_town_after_the_comma_filters_the_streets() {
    let t = Tmp::new("area");
    let g = geo(&merged(&t.0, None));
    // A town 15 km away is still Burley's (Heyburn is about 3 km away); a far town is not.
    assert_eq!(g.forward("1414 Overland Ave, Heyburn", None, 1)[0].kind, HitKind::Address);
    assert!(g.forward("1414 Overland Ave, Stanley", None, 3).iter().all(|h| h.kind != HitKind::Address));
    // A misspelt town still resolves.
    assert_eq!(g.forward("1414 Overland Ave, Burly", None, 1)[0].kind, HitKind::Address);
    // Another state: nothing.
    assert!(g.forward("1414 Overland Ave, Burley, ND", None, 3).iter().all(|h| h.kind != HitKind::Address));
}

#[test]
fn the_town_without_a_comma_is_read_from_the_last_words() {
    let t = Tmp::new("nocomma");
    let g = geo(&merged(&t.0, None));
    let with = &g.forward("1414 Overland Ave, Burley", None, 1)[0];
    for q in ["1414 Overland Ave Burley", "1414 overland avenue burley", "1414 Overland Ave Burley ID", "1414 Overland Ave Burley, Idaho"] {
        let h = &g.forward(q, None, 1)[0];
        assert_eq!((h.kind, h.address.as_str(), h.label.as_str()), (HitKind::Address, with.address.as_str(), with.label.as_str()), "{q}");
    }
    // A town close by counts as after a comma; a far one, of one word or two, gives no address.
    assert_eq!(g.forward("1414 Overland Ave Heyburn", None, 1)[0].kind, HitKind::Address);
    assert!(g.forward("1414 Overland Ave Stanley", None, 3).iter().all(|h| h.kind != HitKind::Address));
    assert!(g.forward("1414 Overland Ave Twin Falls", None, 3).iter().all(|h| h.kind != HitKind::Address));
    // A town in another state is not that town.
    assert!(g.forward("1414 Overland Ave Burley ND", None, 3).iter().all(|h| h.kind != HitKind::Address));
    // No town at the end: the whole text is the street, as before.
    let h = &g.forward("200 W 10th St", Some(BURLEY), 1)[0];
    assert_eq!((h.kind, h.name.as_str()), (HitKind::Address, "200 W 10TH ST"));
}

#[test]
fn a_name_that_starts_with_a_number_is_still_a_name() {
    let t = Tmp::new("seven");
    let db = merged(&t.0, None);
    {
        let c = Connection::open(&db).unwrap();
        let id = merged_id(tile_id_l1(BURLEY.0, BURLEY.1), 9000);
        c.execute(
            "INSERT INTO places(id, name, kind, kind_id, lat, lon, locality, state, source, source_id) VALUES (?1, '7 Eleven', 'shop=convenience', 'convenience', 42.5401, -113.7901, 'Burley', 'ID', 'osm', 'osm:n7')",
            params![id],
        )
        .unwrap();
        c.execute("INSERT INTO places_rt VALUES (?1, 42.5401, 42.5401, -113.7901, -113.7901)", params![id]).unwrap();
        c.execute("INSERT INTO places_fts(rowid, name, alt_names) VALUES (?1, '7 Eleven', '')", params![id]).unwrap();
    }
    let g = geo(&db);
    let h = &g.forward("7 Eleven", Some(BURLEY), 3)[0];
    assert_eq!((h.kind, h.name.as_str()), (HitKind::Place, "7 Eleven"));
    assert_eq!(g.forward("500 Walgreens", Some(BURLEY), 3)[0].name, "Walgreens");
    // A single-region pack has no streets: the address step is skipped.
    let legacy = t.0.join("legacy.sqlite");
    write_fixture_pack(&legacy);
    assert!(geo(&legacy).forward("1414 Overland Ave, Burley", None, 3).iter().all(|h| h.kind != HitKind::Address));
}

#[test]
fn address_ids_route_and_locate() {
    let t = Tmp::new("lookup");
    let db = merged(&t.0, None);
    let c = core(&db);
    let g = geo(&db);
    for q in ["1414 Overland Ave, Burley", "1412 Overland Ave, Burley", "2044 Baseline Rd, Burley"] {
        let h = &g.forward(q, None, 1)[0];
        let e = c.lookup(&h.address).unwrap_or_else(|| panic!("{}", h.address));
        assert!((e.lat - h.lat).abs() < 1e-9 && (e.lon - h.lon).abs() < 1e-9, "{q}");
        assert_eq!(e.name.as_deref(), Some(h.name.as_str()));
        assert_eq!(c.resolve_text(q, None).unwrap().id.as_deref(), Some(h.address.as_str()));
    }
    assert!(c.lookup("addr:0000000000000000/1").is_none());
    assert!(c.lookup(&format!("{}9", g.forward("1414 Overland Ave, Burley", None, 1)[0].address)).is_none(), "14149 is beyond the street");

    let ts = tools(&PlacesCfg { packs: vec![db.to_string_lossy().into_owned()], merged_dir: None, elevation_pmtiles: None });
    let locate = ts.iter().find(|t| t.name() == "locate").unwrap();
    let ctx = ToolCtx { location: None, places: &NoSavedPlaces, now: FIXTURE_NOW, geocoder: None, live_fetcher: None };
    let Ok(ToolOutput::Json(v)) = locate.run(&ctx, &json!({"place": "1414 Overland Avenue, Burley"})) else { panic!("locate") };
    assert_eq!(v["kind"], "address");
    assert_eq!(v["place_name"], "1414 Overland Ave, Burley, ID");
    assert!(v["address"].as_str().unwrap().starts_with("addr:"));
    assert_eq!((v["lat"].as_f64(), v["nearest_town"].as_str()), (Some(42.539), Some("Burley, ID")));
}

#[test]
fn map_search_gives_address_rows() {
    let t = Tmp::new("map");
    let c = core(&merged(&t.0, None));
    let v = search(&c, "1414 Overland Ave, Burley", near(BURLEY));
    let r = &v["results"][0];
    assert_eq!((r["type"].as_str(), r["kind"].as_str(), r["kind_id"].as_str()), (Some("address"), Some("Address"), Some("address")), "{v}");
    assert_eq!((r["name"].as_str(), r["address"].as_str()), (Some("1414 Overland Ave"), Some("1414 Overland Ave, Burley, ID")));
    assert!(r["id"].as_str().unwrap().starts_with("addr:") && r.get("approximate").is_none());
    let v = search(&c, "1412 Overland Avenue", near(BURLEY));
    assert_eq!((v["results"][0]["type"].as_str(), v["results"][0]["approximate"].as_bool()), (Some("address"), Some(true)), "{v}");
    assert_eq!(v["places"], json!({"installed": true, "covers": true, "pending": 0}));
    assert!(v.get("warning_code").is_none());
}

#[test]
fn map_search_for_an_address_in_a_named_town_gives_only_that_towns_addresses() {
    let t = Tmp::new("intown");
    let db = merged(&t.0, None);
    // Burley's Overland Ave again in Stanley, 200 km away: the same numbers on a street of the same name in another town
    let c = Connection::open(&db).unwrap();
    c.execute(
        "INSERT INTO addr_streets(id, uid, street, street_expanded, locality, postal_city, postcode, state, country, lat, lon, min_lat, max_lat, \
         min_lon, max_lon, n, numbers) SELECT 5001, uid || '-stanley', street, street_expanded, 'Stanley', 'Stanley', '83278', state, country, \
         lat + 1.682, lon - 1.149, min_lat + 1.682, max_lat + 1.682, min_lon - 1.149, max_lon - 1.149, n, numbers FROM addr_streets \
         WHERE street = 'Overland Ave' AND id > 1000 LIMIT 1",
        [],
    )
    .unwrap();
    c.execute("INSERT INTO addr_rt SELECT id, min_lat, max_lat, min_lon, max_lon FROM addr_streets WHERE id = 5001", []).unwrap();
    c.execute("INSERT INTO addr_fts(rowid, street, street_expanded) SELECT id, street, street_expanded FROM addr_streets WHERE id = 5001", []).unwrap();
    drop(c);
    let core = core(&db);
    let towns = |v: &Value| v["results"].as_array().unwrap().iter().map(|r| format!("{} {}", r["type"].as_str().unwrap(), r["address"].as_str().unwrap())).collect::<Vec<_>>();
    // each town's own, with or without the comma, wherever the map is
    for (q, at) in [("1414 Overland Ave, Stanley", BURLEY), ("1414 Overland Ave Stanley", BURLEY), ("1414 Overland Ave, Burley", STANLEY), ("1414 Overland Ave Burley", STANLEY)] {
        let v = search(&core, q, near(at));
        let town = q.rsplit([',', ' ']).next().unwrap();
        let got = towns(&v);
        assert!(!got.is_empty(), "{q}: {v}");
        assert!(got.iter().all(|r| r == &format!("address 1414 Overland Ave, {town}, ID")), "{q}: {got:?}");
    }
    // a town with no such address: nothing, not the street of that name in Burley or Stanley
    for (q, town) in [("1414 Overland Ave, Boise", "Boise"), ("1414 Overland Ave Boise", "Boise"), ("1414 Overland Ave, Twin Falls", "Twin Falls")] {
        let v = search(&core, q, near(BURLEY));
        assert_eq!(towns(&v), Vec::<String>::new(), "{q}: {v}");
        assert_eq!(v["interpreted"]["anchor"]["name"], town, "{q}");
    }
    // with no town named, both are addresses, the nearer first
    let got = towns(&search(&core, "1414 Overland Ave", near(STANLEY)));
    assert_eq!(got[..2], ["address 1414 Overland Ave, Stanley, ID".to_string(), "address 1414 Overland Ave, Burley, ID".to_string()]);
}

#[test]
fn warning_codes() {
    let t = Tmp::new("warn");
    let code = |v: &Value| v.get("warning_code").and_then(Value::as_str).map(str::to_string);
    // Nothing installed at all.
    let none = PlacesCore::new(&PlacesCfg { packs: vec![t.0.join("missing.sqlite").to_string_lossy().into_owned()], merged_dir: None, elevation_pmtiles: None });
    let v = search(&none, "pharmacy", near(BURLEY));
    assert_eq!((code(&v).as_deref(), v["warning"].as_str()), (Some("no_places"), Some("no places data is installed")));
    assert_eq!(v["places"], json!({"installed": false, "covers": false, "pending": 0}));
    let offline = PrepareAnswer { ok: false, ..Default::default() };
    assert_eq!(code(&search(&none, "pharmacy", SearchOpts { prepared: Some(offline), ..near(BURLEY) })).as_deref(), Some("no_places"));
    let arriving = PrepareAnswer { pending: 1, ok: true, ..Default::default() };
    let v = search(&none, "pharmacy", SearchOpts { prepared: Some(arriving), ..near(BURLEY) });
    assert_eq!((code(&v).as_deref(), &v["places"]["pending"]), (Some("fetching"), &json!(1)));

    // A merged database with no tiles is nothing installed.
    let empty_dir = t.0.join("empty");
    std::fs::create_dir_all(&empty_dir).unwrap();
    let empty = core(&merged(&empty_dir, Some(&[][..])));
    assert_eq!(code(&search(&empty, "pharmacy", near(BURLEY))).as_deref(), Some("no_places"));

    // Burley's tile only: Burley is covered, Boise is not.
    let burley = core(&merged(&t.0, Some(&[tile_id_l1(BURLEY.0, BURLEY.1)][..])));
    let v = search(&burley, "pharmacy", near(BURLEY));
    assert_eq!((code(&v), &v["places"]["covers"]), (None, &json!(true)), "{v}");
    assert_eq!(v["results"][0]["id"], "category:pharmacy");
    let v = search(&burley, "hospital", near(BOISE));
    assert_eq!((code(&v).as_deref(), &v["places"]["installed"], &v["places"]["covers"]), (Some("not_here"), &json!(true), &json!(false)), "{v}");
    assert_eq!(code(&search(&burley, "hospital", SearchOpts { prepared: Some(offline), ..near(BOISE) })).as_deref(), Some("not_here"));
    assert_eq!(code(&search(&burley, "hospital", SearchOpts { prepared: Some(arriving), ..near(BOISE) })).as_deref(), Some("fetching"));
    // The feed fetched everything there is around Boise (none of it on the phone yet): nothing to warn about.
    let done = PrepareAnswer { ok: true, ..Default::default() };
    assert_eq!(code(&search(&burley, "hospital", SearchOpts { prepared: Some(done), ..near(BOISE) })), None);
    // A single-region pack covers its box, as before.
    let legacy = t.0.join("legacy.sqlite");
    write_fixture_pack(&legacy);
    let lc = core(&legacy);
    assert_eq!(code(&search(&lc, "hospital", near(BOISE))), None);
    assert_eq!(code(&search(&lc, "hospital", near((40.76, -111.89)))).as_deref(), Some("not_here"));
}

#[test]
fn kinds_matched_by_meaning_give_rows_and_their_places() {
    let t = Tmp::new("kinds");
    let c = core(&merged(&t.0, None));
    let kind_vec = |text: &str| Some((FAKE_MODEL.to_string(), fake_embed(text)));
    // The vector of the water body kind's own text, for a query with no word of any category in it.
    let opts = SearchOpts { vector: kind_vec("Lake or other water body: a lake, pond, reservoir or river; not a drinking water source"), ..near(STANLEY) };
    let v = search(&c, "zzqx", opts);
    let r = &v["results"][0];
    assert_eq!((r["id"].as_str(), r["type"].as_str(), r["name"].as_str(), r["matched"].as_str()), (Some("kind:water_body"), Some("category"), Some("Lake or other water body"), Some("meaning")), "{v}");
    assert!(r["category"].is_null());
    assert_eq!(v["meaning"], "used");
    let names: Vec<&str> = v["results"].as_array().unwrap().iter().filter_map(|r| r["name"].as_str()).collect();
    assert!(names.contains(&"Water Hole Lake") && names.contains(&"Stanley Lake"), "{names:?}");

    // A kind whose category is matched too is folded into the category's row.
    let opts = SearchOpts { vector: kind_vec("Drinking water tap: a tap, fountain or pump that the map data marks as drinking water"), ..near(STANLEY) };
    let v = search(&c, "water", opts);
    let ids: Vec<&str> = v["results"].as_array().unwrap().iter().filter_map(|r| r["id"].as_str()).collect();
    assert!(ids.contains(&"category:water") && !ids.iter().any(|i| i.starts_with("kind:")), "{ids:?}");

    // A kind id is a route end: the nearest place of that kind to the centre.
    let e = c.lookup_near("kind:water_body", Some(STANLEY)).unwrap();
    assert_eq!(e.name.as_deref(), Some("Water Hole Lake"));
    assert!(c.lookup("kind:water_body").is_none(), "no centre, no nearest");
    assert!(c.lookup_near("kind:nope", Some(STANLEY)).is_none());
}

#[test]
fn a_kind_a_little_under_the_bar_matches_when_it_stands_clear_of_the_rest() {
    let t = Tmp::new("clear");
    let db = merged(&t.0, None);
    let c = core(&db);
    // a query vector with a set cosine to the drinking water kind's text and none to the other kind and category texts:
    // what a short query ("ER", "vet") gives with bge-m3, a cosine under the bar for one kind and much less for the rest
    let unit = |v: Vec<f32>| {
        let n = v.iter().map(|x| x * x).sum::<f32>().sqrt();
        v.into_iter().map(|x| x / n).collect::<Vec<f32>>()
    };
    let dot = |a: &[f32], b: &[f32]| a.iter().zip(b).map(|(x, y)| x * y).sum::<f32>();
    let packs = PackSet::new(vec![db.clone()], None).current();
    let pack = &packs[0];
    let k = unit(fake_embed("Drinking water tap: a tap, fountain or pump that the map data marks as drinking water"));
    let mut basis = vec![k.clone()];
    let texts = pack.kinds.iter().map(|x| format!("{}: {}", x.label, x.description)).chain(pack.categories.iter().map(|x| format!("{}: {}", x.title, x.description)));
    for text in texts {
        let mut v = fake_embed(&text);
        for b in &basis {
            let d = dot(&v, b);
            v.iter_mut().zip(b).for_each(|(x, y)| *x -= d * y);
        }
        if dot(&v, &v) > 1e-6 {
            basis.push(unit(v));
        }
    }
    let mut other = fake_embed("zzqx unrelated");
    for b in &basis {
        let d = dot(&other, b);
        other.iter_mut().zip(b).for_each(|(x, y)| *x -= d * y);
    }
    let other = unit(other);
    let at = |cos: f32| -> Vec<f32> { k.iter().zip(&other).map(|(a, b)| cos * a + (1.0 - cos * cos).sqrt() * b).collect() };
    let rows = |cos: f32| -> Vec<String> {
        let opts = SearchOpts { near: Some(STANLEY), vector: Some((FAKE_MODEL.to_string(), at(cos))), ..Default::default() };
        let v = c.search("zzqx", &opts, None).unwrap();
        v["results"].as_array().unwrap().iter().filter(|r| r["type"] == "category").map(|r| r["id"].as_str().unwrap().to_string()).collect()
    };
    assert!(rows(0.485).iter().any(|id| id == "kind:drinking_water" || id == "category:water"), "{:?}", rows(0.485));
    assert!(rows(0.42).is_empty(), "{:?}", rows(0.42));
}

#[test]
fn the_nearest_address_is_the_closest_number_within_the_search_distance() {
    let t = Tmp::new("nearaddr");
    let set = PackSet::new(vec![merged(&t.0, None)], None);
    let packs = set.current();
    // On the 1414 door: the number, its street in the expanded form, the town.
    let a = cache_places::address::nearest_address(&packs, 42.5390, -113.7870, 150.0).expect("1414 is on the spot");
    assert_eq!((a.number.as_str(), a.street.as_str(), a.town.as_deref(), a.state.as_deref()), ("1414", "Overland Avenue", Some("Burley"), Some("ID")));
    assert!(a.metres < 1.0);
    assert_eq!(a.line(), "1414 Overland Avenue, Burley");
    // About 60 m east of it: the nearest number is still found, and it is further than the first.
    let b = cache_places::address::nearest_address(&packs, 42.5390, -113.7863, 150.0).expect("a number within 150 m");
    assert!(b.metres > 30.0 && b.metres < 150.0, "{}", b.metres);
    // 5 km from any street: nothing within 150 m (the town's centre is not an address).
    assert!(cache_places::address::nearest_address(&packs, 42.5800, -113.6000, 150.0).is_none());
    // The search distance is honoured: the same point is found with a longer reach and not with a short one.
    assert!(cache_places::address::nearest_address(&packs, 42.5390, -113.7863, 10.0).is_none());
    // Where the pack has no data at all (Stanley, ND is not in a merged tile here), and with no packs: nothing, no panic.
    assert!(cache_places::address::nearest_address(&[], 42.5390, -113.7870, 150.0).is_none());
}
