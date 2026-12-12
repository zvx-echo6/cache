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
