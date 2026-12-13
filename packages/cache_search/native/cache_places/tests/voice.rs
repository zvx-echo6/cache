//! `voice_places`: the places within a radius of a point, as the landmark selection reads them.

use cache_places::fixture::write_fixture_pack;
use cache_places::{Pack, PackSet};
use std::path::PathBuf;

struct Dir(PathBuf);
impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn dir(name: &str) -> Dir {
    let p = std::env::temp_dir().join(format!("cp-voice-{}-{}", std::process::id(), name));
    let _ = std::fs::remove_dir_all(&p);
    std::fs::create_dir_all(&p).unwrap();
    Dir(p)
}

#[test]
fn places_within_a_radius_with_what_the_selection_reads() {
    let d = dir("pack");
    let path = d.0.join("places.sqlite");
    write_fixture_pack(&path);
    let pack = Pack::open(&path).unwrap();
    // the Chevron in Burley, and nothing else within 60 m
    let near = pack.voice_places(42.5400, -113.7900, 60.0).unwrap();
    assert_eq!(near.len(), 1);
    let c = &near[0];
    assert_eq!((c.name.as_deref(), c.kind_id.as_deref(), c.hours.as_deref(), c.confidence), (Some("Chevron"), Some("fuel"), Some("24/7"), Some(0.9)));
    assert!(c.id.starts_with("place:osm:n"), "{}", c.id);
    assert_eq!(c.brand_wikidata, None);
    // a wider circle holds the Walgreens (about 260 m away) too
    let wide = pack.voice_places(42.5400, -113.7900, 400.0).unwrap();
    assert!(wide.iter().any(|p| p.name.as_deref() == Some("Walgreens")));
    assert!(wide.len() > 1);
    // an empty place
    assert!(pack.voice_places(0.0, 0.0, 500.0).unwrap().is_empty());
}

#[test]
fn the_pack_set_lists_a_place_once() {
    let d = dir("set");
    let a = d.0.join("a.sqlite");
    let b = d.0.join("b.sqlite");
    write_fixture_pack(&a);
    write_fixture_pack(&b);
    let set = PackSet::new(vec![a, b], None);
    let near = set.voice_places(42.5400, -113.7900, 60.0);
    assert_eq!(near.len(), 1);
    // outside every pack's region: nothing
    assert!(set.voice_places(10.0, 10.0, 500.0).is_empty());
}

#[test]
fn the_landmark_file_is_read_when_present_and_again_when_it_changes() {
    let d = dir("landmarks");
    let set = PackSet::new(vec![], Some(d.0.clone()));
    // no file: nothing
    assert!(set.landmark_file().is_none());
    let path = d.0.join(cache_places::voice::LANDMARK_FILE);
    std::fs::write(&path, "place_id\tday\tnight\tphrase\tbrand\nplace:osm:n1\t3\t2\tthe church\t\nplace:overture:abc\t\t\t\tPizza Hut\n").unwrap();
    let f = set.landmark_file().expect("file");
    assert_eq!(f.len(), 2);
    let r = f.get("place:osm:n1").unwrap();
    assert_eq!((r.day, r.night, r.phrase.as_str(), r.brand.as_str()), (Some(3), Some(2), "the church", ""));
    let r = f.get("overture:abc").unwrap();
    assert_eq!((r.day, r.night, r.phrase.as_str(), r.brand.as_str()), (None, None, "", "Pizza Hut"));
    assert!(f.get("place:osm:n2").is_none());
    // unchanged: the same read
    assert!(std::sync::Arc::ptr_eq(&f, &set.landmark_file().unwrap()));
    // changed: read again
    std::fs::write(&path, "place_id\tday\tnight\tphrase\tbrand\nplace:osm:n2\t2\t2\tthe bank\t\n").unwrap();
    let g = set.landmark_file().unwrap();
    assert!(g.get("place:osm:n1").is_none() && g.get("place:osm:n2").is_some());
    // removed: nothing again
    std::fs::remove_file(&path).unwrap();
    assert!(set.landmark_file().is_none());
    // no folder at all
    assert!(PackSet::new(vec![], None).landmark_file().is_none());
}

#[test]
fn places_of_some_kinds_only() {
    let d = dir("kinds");
    let path = d.0.join("places.sqlite");
    write_fixture_pack(&path);
    let pack = Pack::open(&path).unwrap();
    // 400 m around the Burley Chevron holds the Chevron (fuel) and the Walgreens: only the fuel place is of the kind asked for
    let fuel = pack.voice_places_of_kinds(42.5400, -113.7900, 400.0, &["fuel"]).unwrap();
    assert_eq!(fuel.len(), 1);
    assert_eq!((fuel[0].name.as_deref(), fuel[0].kind_id.as_deref()), (Some("Chevron"), Some("fuel")));
    // two kinds, none, and an empty list
    assert!(!pack.voice_places_of_kinds(42.5400, -113.7900, 400.0, &["fuel", "pharmacy"]).unwrap().is_empty());
    assert!(pack.voice_places_of_kinds(42.5400, -113.7900, 400.0, &["lake"]).unwrap().is_empty());
    assert!(pack.voice_places_of_kinds(42.5400, -113.7900, 400.0, &[]).unwrap().is_empty());
    // the pack set lists a place once
    let a = d.0.join("a.sqlite");
    let b = d.0.join("b.sqlite");
    write_fixture_pack(&a);
    write_fixture_pack(&b);
    let set = PackSet::new(vec![a, b], None);
    assert_eq!(set.voice_places_of_kinds(42.5400, -113.7900, 400.0, &["fuel"]).len(), 1);
}

#[test]
fn towns_within_a_radius_with_their_kind_and_population() {
    let d = dir("towns");
    let a = d.0.join("a.sqlite");
    let b = d.0.join("b.sqlite");
    write_fixture_pack(&a);
    write_fixture_pack(&b);
    let set = PackSet::new(vec![a, b], None);
    // Burley (10,345) and Heyburn (3,300) are 2.7 km apart: both inside 5 km of Burley, once each
    let t = set.voice_towns(42.5357, -113.7928, 5_000.0);
    let names: Vec<&str> = t.iter().map(|x| x.name.as_str()).collect();
    assert!(names.contains(&"Burley") && names.contains(&"Heyburn"), "{names:?}");
    assert_eq!(t.iter().filter(|x| x.name == "Burley").count(), 1);
    let burley = t.iter().find(|x| x.name == "Burley").unwrap();
    assert_eq!((burley.kind.as_str(), burley.population), ("city", Some(10_345)));
    assert!(burley.id.starts_with("loc:"), "{}", burley.id);
    assert!(!names.contains(&"Rupert"));
    assert!(set.voice_towns(10.0, 10.0, 5_000.0).is_empty());
}
