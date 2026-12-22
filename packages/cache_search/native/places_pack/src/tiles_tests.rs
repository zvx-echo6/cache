//! The tiled build end to end on a small invented area across the level 0 block edge at 112 W (harvest rows, blocks,
//! addresses, cut, common), with a stand-in admins.sqlite.

use crate::addresses::{addresses, street_uid, AddressesCfg};
use crate::blocks::{block_of_tile, blocks, BlocksCfg};
use crate::common::{common, CommonCfg};
use crate::cut::{cut, CutCfg};
use crate::embed::{embed, label_text, Cached};
use crate::harvest::{write, HARVEST_SQL};
use crate::model::{Anchor, AnchorKind, Raw, RawLocality, Wiki};
use crate::rules::Rules;
use cache_places::addr;
use cache_places::fixture::{fake_embed, FAKE_MODEL};
use cache_places::schema::pack_vector;
use std::cell::RefCell;
use cache_places::schema::{tile_id_l1, tile_path_l1};
use rusqlite::Connection;
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::{Path, PathBuf};

const RULES: &str = include_str!("../categories.json");

/// A SpatiaLite POLYGON blob of a rectangle (what admins.sqlite holds).
fn rect_blob(w: f64, s: f64, e: f64, n: f64) -> Vec<u8> {
    let mut b = vec![0x00, 0x01];
    b.extend_from_slice(&4326i32.to_le_bytes());
    for v in [w, s, e, n] {
        b.extend_from_slice(&v.to_le_bytes());
    }
    b.push(0x7c);
    b.extend_from_slice(&3u32.to_le_bytes());
    b.extend_from_slice(&1u32.to_le_bytes());
    b.extend_from_slice(&5u32.to_le_bytes());
    for (x, y) in [(w, s), (e, s), (e, n), (w, n), (w, s)] {
        b.extend_from_slice(&x.to_le_bytes());
        b.extend_from_slice(&y.to_le_bytes());
    }
    b.push(0xfe);
    b
}

fn write_admins(p: &Path) {
    let _ = std::fs::remove_file(p);
    let c = Connection::open(p).unwrap();
    c.execute_batch("CREATE TABLE admins (admin_level INTEGER, iso_code TEXT, name TEXT, geom BLOB);").unwrap();
    c.execute("INSERT INTO admins VALUES (4, 'UT', 'Utah', ?1)", [rect_blob(-114.05, 37.0, -109.05, 42.0)]).unwrap();
    c.execute("INSERT INTO admins VALUES (4, 'NV', 'Nevada', ?1)", [rect_blob(-120.0, 35.0, -114.05, 42.0)]).unwrap();
}

#[allow(clippy::too_many_arguments)]
fn place(source: &'static str, id: &str, name: &str, cat: Option<&str>, kind: &str, kind_id: &str, lat: f64, lon: f64) -> Raw {
    Raw {
        ele_m: None,
        source,
        source_id: id.into(),
        name: Some(name.into()),
        alt: vec![],
        category: cat.map(String::from),
        kind: kind.into(),
        kind_id: Some(kind_id.into()),
        lat,
        lon,
        street: None,
        city: None,
        phone: None,
        hours: None,
        website: None,
        confidence: Some(0.95),
        wiki: Wiki::default(),
        brand_wikidata: None,
        enrich: None,
        matched: None,
        extent: None,
        arrival: None,
    }
}

fn town(id: &str, name: &str, kind: &str, lat: f64, lon: f64) -> RawLocality {
    RawLocality { source_id: id.into(), name: name.into(), alt: vec![], kind: kind.into(), lat, lon, population: None, wiki: Wiki::default() }
}

fn gunzip(p: &Path) -> Vec<u8> {
    let mut out = Vec::new();
    flate2::read::GzDecoder::new(std::fs::File::open(p).unwrap()).read_to_end(&mut out).unwrap();
    out
}

#[test]
fn a_tiled_build_across_a_block_edge() {
    let dir: PathBuf = std::env::temp_dir().join(format!("places_pack_tiles_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let rules = Rules::parse(RULES).unwrap();
    let admins = dir.join("admins.sqlite");
    write_admins(&admins);

    // The same Walgreens from both sources, 85 m apart on either side of 112 W (a block edge); a cafe east of the edge
    // whose nearest town is west of it; a hamlet; and a pharmacy in Nevada.
    let mut walgreens_osm = place("osm", "osm:n1", "Walgreens", Some("pharmacy"), "amenity=pharmacy", "pharmacy", 40.5, -111.9995);
    walgreens_osm.hours = Some("Mo-Su 08:00-22:00".into());
    let mut walgreens_ov = place("overture", "overture:a", "Walgreens", Some("pharmacy"), "pharmacy_and_drug_store", "pharmacy", 40.5, -112.0005);
    walgreens_ov.phone = Some("+1 801 555 0100".into());
    let cafe = place("overture", "overture:b", "Edge Cafe", None, "cafe", "cafe", 40.5, -111.98);
    let diner = place("overture", "overture:c", "Ruth's Diner", None, "casual_eatery", "diner", 40.51, -111.97);
    let nv = place("osm", "osm:n2", "Battle Mountain Pharmacy", Some("pharmacy"), "amenity=pharmacy", "pharmacy", 40.73, -116.5);
    let harvest = dir.join("harvest.sqlite");
    {
        let c = Connection::open(&harvest).unwrap();
        c.execute_batch(HARVEST_SQL).unwrap();
        write(
            &c,
            vec![walgreens_osm, walgreens_ov, cafe, diner, nv],
            vec![town("osm:n10", "Edgeville", "town", 40.5, -112.05), town("osm:n11", "Tiny", "hamlet", 40.52, -111.95), town("osm:n12", "Battle Mountain", "town", 40.64, -116.93)],
            vec![],
        )
        .unwrap();
        c.execute_batch("CREATE INDEX raw_tile ON raw(tile); INSERT INTO meta VALUES ('sources', 'test');").unwrap();
    }
    let blocks_dir = dir.join("blocks");
    let r = blocks(
        &BlocksCfg { harvest: harvest.clone(), admins: admins.clone(), out: blocks_dir.clone(), bbox: None, halo: 0.25, jobs: 2, country: "US".into() },
        &rules,
        RULES,
    )
    .unwrap();
    let east = tile_id_l1(40.5, -111.9995);
    let west = tile_id_l1(40.5, -112.0005);
    assert_ne!(block_of_tile(east), block_of_tile(west));
    assert_eq!(r.len(), 3, "the two blocks of the edge and Nevada's");
    // The Walgreens is written once, merged, by the block that holds the OSM point.
    let (mut walgreens, mut total) = (0, 0);
    for b in &r {
        let c = Connection::open(blocks_dir.join(format!("{}.sqlite", b.block))).unwrap();
        walgreens += c.query_row("SELECT COUNT(*) FROM places WHERE name = 'Walgreens'", [], |r| r.get::<_, i64>(0)).unwrap();
        total += c.query_row("SELECT COUNT(*) FROM places", [], |r| r.get::<_, i64>(0)).unwrap();
    }
    assert_eq!((walgreens, total), (1, 4));
    let e = Connection::open(blocks_dir.join(format!("{}.sqlite", block_of_tile(east)))).unwrap();
    let (src, phone, hours): (String, String, String) =
        e.query_row("SELECT source, phone, hours FROM places WHERE name = 'Walgreens'", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap();
    assert_eq!((src.as_str(), phone.as_str(), hours.as_str()), ("osm+overture", "+1 801 555 0100", "Mo-Su 08:00-22:00"));
    // The cafe's town is across the edge.
    let (loc, state): (String, String) = e.query_row("SELECT locality, state FROM places WHERE name = 'Edge Cafe'", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    assert_eq!((loc.as_str(), state.as_str()), ("Edgeville", "UT"));
    assert_eq!(e.query_row("SELECT COUNT(*) FROM localities", [], |r| r.get::<_, i64>(0)).unwrap(), 1, "only Tiny is east of the edge");
    drop(e);

    // The wiki step's summaries on a place and a town, then the vectors of the notable ones (a stand-in embedder),
    // through the embed cache.
    let block_file = |tile: u32| blocks_dir.join(format!("{}.sqlite", block_of_tile(tile)));
    Connection::open(block_file(east)).unwrap().execute("UPDATE places SET summary = 'A cafe at the block edge.' WHERE name = 'Edge Cafe'", []).unwrap();
    Connection::open(block_file(west)).unwrap().execute("UPDATE localities SET summary = 'A town west of the edge.' WHERE name = 'Edgeville'", []).unwrap();
    let ecache = dir.join("embed-cache.sqlite");
    let block_paths = crate::wiki::packs_in(&blocks_dir).unwrap();
    let asked = RefCell::new(Vec::<String>::new());
    let mut f = |t: &str| {
        asked.borrow_mut().push(t.to_string());
        Ok(fake_embed(t))
    };
    {
        let mut ce = Cached::new(Some(&ecache), "model-a", &mut f).unwrap();
        let er = embed(&block_paths, None, FAKE_MODEL, "model-a", &mut ce, &mut |_| {}).unwrap();
        assert_eq!((er.blocks, er.places, er.localities, ce.embedded, ce.hits), (3, 1, 1, 2, 0));
    }
    let mut seen = asked.borrow().clone();
    seen.sort();
    assert_eq!(seen, ["Edge Cafe. A cafe at the block edge.", "Edgeville. A town west of the edge."]);

    // Addresses: a street with a repeated number (two units) and no postal city, a street whose postal city is the town
    // in capitals, and one in Nevada, in the order the extract sorts them.
    let csv = dir.join("addresses.csv");
    let t = tile_id_l1(40.5, -111.99);
    let nvt = tile_id_l1(40.73, -116.5);
    let mut lines = vec!["id,number,street,unit,postcode,postal_city,state,country,lat,lon,tile,source".to_string()];
    for (id, num, street, unit, pc, city, lat, lon) in [
        ("a1", "10", "MAIN ST", "", "84000", "EDGEVILLE", 40.501, -111.99),
        ("a2", "12", "MAIN ST", "", "84000", "EDGEVILLE", 40.501, -111.9898),
        ("a8", "16", "MAIN ST", "", "84000", "Edgeville", 40.501, -111.9896),
        ("a3", "12", "S STATE ST", "A", "84000", "", 40.5, -111.99),
        ("a4", "12", "S STATE ST", "B", "84000", "", 40.5001, -111.99),
        ("a5", "14A", "S STATE ST", "", "84000", "", 40.5002, -111.99),
        ("a6", "10", "S STATE ST", "", "84000", "", 40.4999, -111.99),
    ] {
        // One number of Main St (a8) comes from OpenAddresses, as `oa-merge` writes it.
        let source = if id == "a8" { "oa:us/id/test" } else { "" };
        lines.push(format!("{id},{num},{street},{unit},{pc},{city},UT,US,{lat},{lon},{t},{source}"));
    }
    lines.push(format!("a7,1,Front St,,89820,Battle Mountain,NV,US,40.73,-116.5,{nvt},"));
    std::fs::write(&csv, lines.join("\n") + "\n").unwrap();
    let addr_db = dir.join("addresses.sqlite");
    let ar = addresses(&AddressesCfg { csv, blocks: blocks_dir.clone(), admins, out: addr_db.clone(), bbox: Some([-113.0, 40.0, -111.0, 41.0]) }).unwrap();
    // "EDGEVILLE" and "Edgeville" are one town, so one row.
    assert_eq!((ar.read, ar.streets, ar.numbers, ar.repeats, ar.expanded), (7, 2, 6, 1, 2));

    let out = dir.join("out");
    let tiles = cut(&CutCfg { blocks: blocks_dir.clone(), addresses: Some(addr_db), out: out.clone(), build: "na-places-2026-10-28".into(), bbox: Some([-113.0, 40.0, -111.0, 41.0]), jobs: 2 })
        .unwrap();
    assert_eq!(tiles.iter().map(|t| t.tile).collect::<Vec<_>>(), [west, east], "Nevada is outside the box");
    let index = std::fs::read_to_string(out.join("na-places-2026-10-28/index.tsv")).unwrap();
    assert_eq!(index.lines().count(), 2);
    for (line, t) in index.lines().zip(&tiles) {
        let f: Vec<&str> = line.split('\t').collect();
        let raw = gunzip(&out.join(format!("na-places-2026-10-28/{}.sqlite.gz", f[0])));
        assert_eq!(f[0], tile_path_l1(t.tile));
        assert_eq!(f[1].parse::<usize>().unwrap(), raw.len());
        assert_eq!(f[2], Sha256::digest(&raw).iter().map(|b| format!("{b:02x}")).collect::<String>());
        assert_eq!(f[3].parse::<u64>().unwrap(), std::fs::metadata(out.join(format!("na-places-2026-10-28/{}.sqlite.gz", f[0]))).unwrap().len());
    }
    let open_tile = |tile: u32| {
        let p = dir.join(format!("{tile}.sqlite"));
        std::fs::write(&p, gunzip(&out.join(format!("na-places-2026-10-28/{}.sqlite.gz", tile_path_l1(tile))))).unwrap();
        Connection::open(p).unwrap()
    };
    let c = open_tile(east);
    let n = |c: &Connection, sql: &str| c.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap();
    assert_eq!(n(&c, "SELECT COUNT(*) FROM places"), 3);
    assert_eq!(n(&c, "SELECT MIN(id) FROM places"), 1);
    assert_eq!(n(&c, "SELECT n FROM tile_counts WHERE what = 'category' AND id = 'pharmacy'"), 1);
    assert_eq!(n(&c, "SELECT n FROM tile_counts WHERE what = 'kind' AND id = 'diner'"), 1);
    // Edgeville is a context town of the east tile (5 km west of its cell); the hamlet is not one of the west tile's.
    let ctx: Vec<String> = c.prepare("SELECT name FROM localities_ctx").unwrap().query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect();
    assert_eq!(ctx, ["Edgeville"]);
    let w = open_tile(west);
    assert_eq!(n(&w, "SELECT COUNT(*) FROM localities_ctx"), 0);
    assert_eq!(n(&w, "SELECT COUNT(*) FROM localities"), 1);
    // The notable place's and town's vectors are in their tiles, under the tiles' own ids.
    let cafe_vec: Vec<u8> = c.query_row("SELECT v.vec FROM vectors v JOIN places p ON p.id = v.ref WHERE v.kind = 'place' AND p.name = 'Edge Cafe'", [], |r| r.get(0)).unwrap();
    assert_eq!(cafe_vec, pack_vector(&fake_embed("Edge Cafe. A cafe at the block edge.")));
    assert_eq!((n(&c, "SELECT COUNT(*) FROM vectors"), n(&w, "SELECT COUNT(*) FROM vectors WHERE kind = 'locality' AND ref = 1")), (1, 1));
    let meta = |c: &Connection, k: &str| c.query_row("SELECT value FROM meta WHERE key = ?1", [k], |r| r.get::<_, String>(0)).unwrap();
    assert_eq!(meta(&c, "tile"), east.to_string());
    assert_eq!(meta(&c, "tile_schema"), "1");
    let counts: serde_json::Value = serde_json::from_str(&meta(&c, "counts")).unwrap();
    assert_eq!(counts, serde_json::json!({"places": 3, "localities": 1, "localities_ctx": 1, "addr_streets": 2, "addresses": 6}));
    // The street rows: the town by the nearest-town rule and by the postal city, the written-out form, the numbers.
    let row = |street: &str| -> (Option<String>, Option<String>, String, i64, Vec<u8>, f64, f64) {
        c.query_row("SELECT street_expanded, locality, uid, n, numbers, lat, lon FROM addr_streets WHERE street = ?1", [street], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?))
        })
        .unwrap()
    };
    // Words in capitals are stored with a capital first letter; the uid is the source's street.
    let (exp, loc, uid, k, blob, lat, lon) = row("S State St");
    assert_eq!((exp.as_deref(), loc.as_deref(), k), (Some("South State Street"), Some("Edgeville"), 3));
    assert_eq!(uid, street_uid("S STATE ST", "84000", "Edgeville", t));
    let nums: Vec<String> = addr::decode(&blob, lat, lon).unwrap().iter().map(|e| e.number()).collect();
    assert_eq!(nums, ["10", "12", "14A"]);
    let twelve = addr::decode(&blob, lat, lon).unwrap().into_iter().find(|e| e.number() == "12").unwrap();
    assert!((twelve.lat - 40.5).abs() < 1e-6, "the first unit's point");
    let (exp, loc, _, k, _, _, _) = row("Main St");
    assert_eq!((exp.as_deref(), loc.as_deref(), k), (Some("Main Street"), Some("Edgeville"), 3));
    let src = |street: &str| c.query_row("SELECT source FROM addr_streets WHERE street = ?1", [street], |r| r.get::<_, Option<String>>(0)).unwrap();
    assert_eq!((src("Main St").as_deref(), src("S State St")), (Some("oa:us/id/test"), None));
    let city: String = c.query_row("SELECT postal_city FROM addr_streets WHERE street = 'Main St'", [], |r| r.get(0)).unwrap();
    assert_eq!(city, "Edgeville", "EDGEVILLE in the source");

    // The common file: the rule kinds, then the derived kinds with a reviewed line or the data's own words.
    let tax = dir.join("taxonomy.tsv");
    std::fs::write(&tax, "category\tpath\ncafe\tfood_and_drink > casual_eatery > cafe\ndiner\tfood_and_drink > casual_eatery > diner\n").unwrap();
    let described = dir.join("kinds-described.tsv");
    std::fs::write(&described, "kind\tdescription\tmodel\tdate\ndiner\tA casual restaurant serving breakfast, lunch and dinner.\tclaude-haiku-5-5\t2026-10-28\n").unwrap();
    let cp = out.join("na-places-2026-10-28/common.sqlite");
    let cr = common(
        &CommonCfg {
            blocks: blocks_dir.clone(),
            out: cp.clone(),
            build: "na-places-2026-10-28".into(),
            taxonomy: Some(tax.clone()),
            described: Some(described.clone()),
            overture_release: "2026-10-21.0".into(),
            osm_source: "test".into(),
            oa_attribution: None,
        },
        &rules,
        RULES,
    )
    .unwrap();
    assert_eq!((cr.described, cr.from_taxonomy, cr.states), (1, 1, 2));
    let m = Connection::open(&cp).unwrap();
    let desc = |id: &str| m.query_row("SELECT description FROM kinds WHERE id = ?1", [id], |r| r.get::<_, String>(0)).unwrap();
    assert_eq!(desc("diner"), "A casual restaurant serving breakfast, lunch and dinner.");
    assert_eq!(desc("cafe"), "Cafe (food and drink, casual eatery)");
    assert!(!desc("pharmacy").is_empty(), "a rule kind keeps the rules' description");
    assert_eq!(meta(&m, "tile_schema"), "1");
    assert_eq!(meta(&m, "levels"), "[1]");
    assert_eq!(n(&m, "SELECT COUNT(*) FROM categories"), rules.categories.len() as i64);

    // The summary of the blocks (kept when a region's blocks are deleted) gives the same kinds and states.
    let sum_dir = dir.join("summaries");
    std::fs::create_dir_all(&sum_dir).unwrap();
    let (pairs, sum_states) = crate::common::summarize(&blocks_dir, &sum_dir.join("1.sqlite")).unwrap();
    assert!(pairs > 0 && sum_states == 2, "{pairs} {sum_states}");
    let cp2 = out.join("na-places-2026-10-28/common-from-summary.sqlite");
    let cr2 = common(
        &CommonCfg {
            blocks: sum_dir,
            out: cp2.clone(),
            build: "na-places-2026-10-28".into(),
            taxonomy: Some(tax),
            described: Some(described),
            overture_release: "2026-10-21.0".into(),
            osm_source: "test".into(),
            oa_attribution: None,
        },
        &rules,
        RULES,
    )
    .unwrap();
    assert_eq!((cr2.kinds, cr2.described, cr2.from_taxonomy, cr2.states), (cr.kinds, cr.described, cr.from_taxonomy, cr.states));
    let m2 = Connection::open(&cp2).unwrap();
    let kinds_of = |c: &Connection| -> Vec<(String, String)> {
        let mut st = c.prepare("SELECT id, description FROM kinds ORDER BY sort").unwrap();
        st.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(|r| r.unwrap()).collect()
    };
    assert_eq!(kinds_of(&m), kinds_of(&m2));
    drop(m2);

    // The common file's vectors: every category and every kind, from the text `common` wrote.
    let (cats, kinds) = (n(&m, "SELECT COUNT(*) FROM categories") as usize, n(&m, "SELECT COUNT(*) FROM kinds") as usize);
    drop(m);
    asked.borrow_mut().clear();
    {
        let mut ce = Cached::new(Some(&ecache), "model-a", &mut f).unwrap();
        let er = embed(&block_paths, Some(&cp), FAKE_MODEL, "model-a", &mut ce, &mut |_| {}).unwrap();
        assert_eq!((er.categories, er.kinds), (cats, kinds));
        assert_eq!(ce.hits, 2 + (cats + kinds - ce.embedded), "the blocks' texts come from the cache");
    }
    assert!(!asked.borrow().iter().any(|t| t.starts_with("Edge Cafe")), "a cached text is not embedded again");
    let m = Connection::open(&cp).unwrap();
    assert_eq!(n(&m, "SELECT COUNT(*) FROM vectors WHERE kind = 'category'") as usize, cats);
    assert_eq!(n(&m, "SELECT COUNT(*) FROM vectors WHERE kind = 'kind'") as usize, kinds);
    let diner: Vec<u8> = m.query_row("SELECT vec FROM vectors WHERE kind = 'kind' AND ref = 'diner'", [], |r| r.get(0)).unwrap();
    let diner_text = label_text(&rules.kind_label("diner"), "A casual restaurant serving breakfast, lunch and dinner.");
    assert_eq!(diner, pack_vector(&fake_embed(&diner_text)));
    assert_eq!((meta(&m, "embed_model"), meta(&m, "embed_dims"), meta(&m, "embed_model_sha256")), (FAKE_MODEL.to_string(), "64".to_string(), "model-a".to_string()));
    // A second run embeds nothing; another model file embeds everything again.
    asked.borrow_mut().clear();
    {
        let mut ce = Cached::new(Some(&ecache), "model-a", &mut f).unwrap();
        embed(&block_paths, Some(&cp), FAKE_MODEL, "model-a", &mut ce, &mut |_| {}).unwrap();
        assert_eq!((ce.embedded, ce.hits), (0, 2 + cats + kinds));
        let mut g = |t: &str| Ok(fake_embed(t));
        let mut other = Cached::new(Some(&ecache), "model-b", &mut g).unwrap();
        embed(&block_paths, None, FAKE_MODEL, "model-b", &mut other, &mut |_| {}).unwrap();
        assert_eq!((other.embedded, other.hits), (2, 0));
    }
    assert!(asked.borrow().is_empty());
    drop((c, w, m));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn arrival_points_survive_the_tiled_build() {
    let dir: PathBuf = std::env::temp_dir().join(format!("places_pack_arrival_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let rules = Rules::parse(RULES).unwrap();
    let admins = dir.join("admins.sqlite");
    write_admins(&admins);
    // An airport (an OSM area) with its terminal near the block edge at 112 W, the terminal's doors in the next block's halo
    // side of the edge, and a cafe with none.
    let mut field = place("osm", "osm:w20", "Edge Field", None, "aeroway=aerodrome", "aerodrome", 40.60, -111.98);
    field.extent = Some([40.58, -112.01, 40.62, -111.95]);
    field.ele_m = Some(1331.0);
    let cafe = place("osm", "osm:n21", "Edge Cafe", None, "amenity=cafe", "cafe", 40.61, -111.97);
    let door = |lon: f64| Anchor { kind: AnchorKind::Entrance, lat: 40.5901, lon, extent: [40.5901, lon, 40.5901, lon] };
    let anchors = vec![Anchor { kind: AnchorKind::Terminal, lat: 40.5905, lon: -112.0, extent: [40.5900, -112.0020, 40.5910, -111.9980] }, door(-112.0010), door(-112.0003), door(-111.9995)];
    let harvest = dir.join("harvest.sqlite");
    {
        let c = Connection::open(&harvest).unwrap();
        c.execute_batch(HARVEST_SQL).unwrap();
        write(&c, vec![field, cafe], vec![], anchors).unwrap();
        c.execute_batch("CREATE INDEX raw_tile ON raw(tile); INSERT INTO meta VALUES ('sources', 'test');").unwrap();
    }
    let blocks_dir = dir.join("blocks");
    let r = blocks(&BlocksCfg { harvest, admins, out: blocks_dir.clone(), bbox: None, halo: 0.25, jobs: 1, country: "US".into() }, &rules, RULES).unwrap();
    assert_eq!(r.iter().map(|b| b.arrivals).sum::<usize>(), 1, "anchors alone make no block of their own");
    let out = dir.join("out");
    cut(&CutCfg { blocks: blocks_dir.clone(), addresses: None, out: out.clone(), build: "na-places-2026-10-29".into(), bbox: None, jobs: 1 }).unwrap();
    let tile = tile_id_l1(40.60, -111.98);
    let p = dir.join("t.sqlite");
    std::fs::write(&p, gunzip(&out.join(format!("na-places-2026-10-29/{}.sqlite.gz", tile_path_l1(tile))))).unwrap();
    let c = Connection::open(p).unwrap();
    let got: (Option<f64>, Option<f64>, Option<f64>) = c.query_row("SELECT arrival_lat, arrival_lon, ele_m FROM places WHERE name = 'Edge Field'", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap();
    assert_eq!(got, (Some(40.5901), Some(-112.0003), Some(1331.0)), "the terminal's middle door, though it is across the block edge");
    let none: Option<f64> = c.query_row("SELECT arrival_lat FROM places WHERE name = 'Edge Cafe'", [], |r| r.get(0)).unwrap();
    assert_eq!(none, None);
    drop(c);
    for entry in std::fs::read_dir(&blocks_dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_some_and(|ext| ext == "sqlite") {
            Connection::open(path).unwrap().execute_batch("ALTER TABLE places DROP COLUMN ele_m;").unwrap();
        }
    }
    let out = dir.join("out-from-old-blocks");
    cut(&CutCfg { blocks: blocks_dir, addresses: None, out: out.clone(), build: "na-places-2026-10-29".into(), bbox: None, jobs: 1 }).unwrap();
    let old = dir.join("old.sqlite");
    std::fs::write(&old, gunzip(&out.join(format!("na-places-2026-10-29/{}.sqlite.gz", tile_path_l1(tile))))).unwrap();
    let c = Connection::open(old).unwrap();
    let missing: Option<f64> = c.query_row("SELECT ele_m FROM places WHERE name = 'Edge Field'", [], |r| r.get(0)).unwrap();
    assert_eq!(missing, None);
    drop(c);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn harvest_rows_round_trip() {
    let mut p = place("osm", "osm:w9", "Burley High", None, "amenity=school", "school", 42.53, -113.79);
    p.alt = vec!["BHS".into()];
    p.enrich = Some(("hospital".into(), 250.0));
    let j = serde_json::to_string(&p).unwrap();
    let back: Raw = serde_json::from_str(&j).unwrap();
    assert_eq!((back.lat, back.lon, back.alt.clone(), back.enrich.clone()), (42.53, -113.79, vec!["BHS".to_string()], Some(("hospital".to_string(), 250.0))));
    assert_eq!(back.source, "", "the source is the harvest's column, not the JSON");
    assert!(!j.contains("arrival") && !j.contains("extent"), "a point with no arrival point writes neither");
    p.extent = Some([42.52, -113.80, 42.54, -113.78]);
    p.arrival = Some((42.535, -113.785));
    let back: Raw = serde_json::from_str(&serde_json::to_string(&p).unwrap()).unwrap();
    assert_eq!((back.extent, back.arrival), (p.extent, p.arrival));
    assert_eq!(crate::model::source_name("osm+overture"), Some("osm+overture"));
    assert_eq!(crate::model::source_name("elsewhere"), None);
}

/// Two extracts that overlap at an edge read the same OSM element twice; the harvest keeps it once.
struct Fixed(Vec<Raw>);
impl crate::model::PlaceSource for Fixed {
    fn describe(&self) -> String {
        "fixed rows".into()
    }
    fn read(&mut self, _rules: &Rules, out: &mut crate::model::Harvest) -> Result<(), String> {
        for r in &self.0 {
            out.place(r.clone());
        }
        Ok(())
    }
}

#[test]
fn an_osm_element_read_from_two_extracts_is_kept_once() {
    let rules = Rules::parse(RULES).unwrap();
    let dir = std::env::temp_dir().join(format!("harvest_twice_{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let a = vec![place("osm", "osm:w1", "Edge Cafe", Some("cafe"), "cafe", "cafe", 40.5, -112.0), place("osm", "osm:w2", "Other Cafe", Some("cafe"), "cafe", "cafe", 40.6, -112.0)];
    let b = vec![place("osm", "osm:w1", "Edge Cafe", Some("cafe"), "cafe", "cafe", 40.5, -112.0), place("overture", "overture:o1", "Third Cafe", Some("cafe"), "cafe", "cafe", 40.7, -112.0)];
    let mut sources: Vec<Box<dyn crate::model::PlaceSource>> = vec![Box::new(Fixed(a)), Box::new(Fixed(b))];
    let out = dir.join("harvest.sqlite");
    let r = crate::harvest::harvest(&rules, RULES, &mut sources, true, &out).unwrap();
    assert_eq!(r.places, 3, "w1 once, w2, and the Overture place");
    let c = Connection::open(&out).unwrap();
    let ids: i64 = c.query_row("SELECT COUNT(*) FROM raw WHERE what = 'place' AND json LIKE '%osm:w1%'", [], |r| r.get(0)).unwrap();
    assert_eq!(ids, 1);
    let _ = std::fs::remove_dir_all(&dir);
}
