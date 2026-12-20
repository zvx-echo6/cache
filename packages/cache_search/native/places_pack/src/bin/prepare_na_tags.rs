//! Extract OSM language and administrative tags alongside the unchanged voice_names geometry.

use osmpbf::{Element, ElementReader};
use serde::Serialize;
use std::collections::BTreeMap;
use std::io::{self, BufWriter, Write};

#[derive(Serialize)]
struct TagRecord<'a> {
    osm_type: &'static str,
    id: i64,
    version: u32,
    tags: BTreeMap<&'a str, &'a str>,
}

fn context_tags<'a>(tags: impl Iterator<Item = (&'a str, &'a str)>) -> BTreeMap<&'a str, &'a str> {
    let mut context = BTreeMap::new();
    let mut named = false;
    for (key, value) in tags {
        named |= matches!(key, "name" | "name:en" | "name:es" | "name:fr");
        if matches!(key, "name:es" | "name:fr" | "is_in") || key.starts_with("is_in:") {
            context.insert(key, value);
        }
    }
    if named {
        context
    } else {
        BTreeMap::new()
    }
}

fn run(pbf: &str) -> Result<(), Box<dyn std::error::Error>> {
    let mut writer = BufWriter::new(io::stdout().lock());
    let mut write_result = Ok(());
    ElementReader::from_path(pbf)?.for_each(|element| {
        if write_result.is_err() {
            return;
        }
        let (osm_type, id, version, tags) = match element {
            Element::Node(node) => (
                "node", node.id(), node.info().version().unwrap_or(0), context_tags(node.tags()),
            ),
            Element::DenseNode(node) => (
                "node", node.id(), node.info().map(|info| info.version()).unwrap_or(0),
                context_tags(node.tags()),
            ),
            Element::Way(way) => (
                "way", way.id(), way.info().version().unwrap_or(0), context_tags(way.tags()),
            ),
            Element::Relation(relation) => (
                "relation", relation.id(), relation.info().version().unwrap_or(0),
                context_tags(relation.tags()),
            ),
        };
        if !tags.is_empty() {
            let record = TagRecord { osm_type, id, version: version.max(0) as u32, tags };
            write_result = serde_json::to_writer(&mut writer, &record)
                .map_err(io::Error::other)
                .and_then(|()| writer.write_all(b"\n"));
        }
    })?;
    write_result?;
    writer.flush()?;
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args().collect();
    let [_, pbf] = args.as_slice() else {
        return Err("usage: prepare_na_tags <region.osm.pbf>".into());
    };
    run(pbf)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn captures_explicit_language_and_admin_tags() {
        let tags = [
            ("name", "Montréal"), ("name:fr", "Montréal"), ("name:es", "Montreal"),
            ("is_in:province", "Québec"), ("is_in:country_code", "CA"),
            ("note", "irrelevant"),
        ];
        assert_eq!(
            context_tags(tags.into_iter()).into_keys().collect::<Vec<_>>(),
            ["is_in:country_code", "is_in:province", "name:es", "name:fr"],
        );
        assert!(context_tags([("name", "Peña")].into_iter()).is_empty());
    }
}
