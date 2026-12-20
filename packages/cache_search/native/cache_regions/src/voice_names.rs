//! Shared, version 1 voice-name key and geographic cell helpers.
use unicode_normalization::UnicodeNormalization;

/// Normalize typographic apostrophes, NFC, case, and whitespace for dictionary keys.
pub fn key(text: &str) -> String {
    let apostrophes: String = text.chars().map(apostrophe).collect();
    apostrophes
        .nfc()
        .flat_map(char::to_lowercase)
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn apostrophe(c: char) -> char {
    match c {
        '\u{2018}' | '\u{2019}' | '\u{02bc}' | '\u{FF07}' => '\'',
        _ => c,
    }
}

/// Return sorted unique level-1 cells for a point or the vertices of a line.
pub fn cells_for_points(points: &[(f64, f64)]) -> Vec<u64> {
    let mut cells: Vec<u64> = points
        .iter()
        .filter(|(lat, lon)| lat.is_finite() && lon.is_finite())
        .map(|(lat, lon)| super::geo::tile_id(1, *lon, *lat))
        .collect();
    cells.sort_unstable();
    cells.dedup();
    cells
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn normalizes_nfc_apostrophes_and_spacing() {
        assert_eq!(key("  COEUR D’ALÈNE  "), "coeur d'alène");
        assert_eq!(key("Cafe\u{301}"), "café");
    }
    #[test]
    fn lookup_keys_use_device_word_boundaries() {
        assert_eq!(span_keys("(D’Alène North)"), ["d'alène", "d'alène north", "north"]);
        assert_eq!(span_keys("1045"), ["1045"]);
    }
    #[test]
    fn cells_are_sorted_unique() {
        assert_eq!(cells_for_points(&[(43.6, -116.2), (43.61, -116.2)]).len(), 1);
    }

    #[test]
    fn allowed_phones_and_vowel_clusters_match_joe() {
        let raw = include_str!("../../../../cache_voice/test/fixtures/en_US-joe-medium.onnx.json");
        let cfg: serde_json::Value = serde_json::from_str(raw).unwrap();
        let phones = cfg["phoneme_id_map"].as_object().unwrap();
        let clusters = cfg["vowel_clusters"].as_array().unwrap();
        let (letters, modifiers) = joe_symbols();
        assert!(letters
            .chars()
            .chain(modifiers.chars())
            .all(|c| phones.contains_key(&c.to_string())));
        let merged: Vec<String> = clusters
            .iter()
            .map(|cluster| cluster.as_array().unwrap().iter().map(|p| p.as_str().unwrap()).collect())
            .collect();
        assert_eq!(merged, ["aɪ", "aʊ", "eɪ", "oʊ", "ɔɪ"]);
        for merged in merged {
            assert!(valid_ipa(&merged) && phones.contains_key(&merged));
        }
        assert!(valid_ipa("kˌɔːɹ dəlˈeɪn"));
        for bad in ["^", "a_b", "a$", "a.b", "a\n", "ˈ", " a", "a  b", "a\u{e000}"] {
            assert!(!valid_ipa(bad), "{bad:?}");
        }
    }
}

mod delivery;
pub(crate) use delivery::NamesState;

use crate::{index, sha256_hex};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::Read;
use unicode_normalization::char::is_combining_mark;
use unicode_segmentation::UnicodeSegmentation;

pub const MAX_INDEX_BYTES: u64 = 12 * 1024 * 1024;
pub const MAX_INDEX_GZ: u64 = 6 * 1024 * 1024;
pub const MAX_SHARD_BYTES: u64 = 2 * 1024 * 1024;
pub const MAX_SHARD_GZ: u64 = 1024 * 1024;
pub const MAX_SHARD_ROWS: usize = 16_384;
pub const MAX_KEY_BYTES: usize = 256;
pub const CELL_COUNT: u64 = 180 * 360;
pub const FORMAT: u8 = 1;

/// Whether a dictionary key satisfies the on-device shard format.
pub fn valid_key(name: &str) -> bool {
    name.len() <= MAX_KEY_BYTES
        && !name.chars().any(char::is_control)
        && name.chars().any(char::is_alphanumeric)
        && key(name) == name
}

/// The app's pinned voice contract. A core opened without this config never fetches names.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct Contract {
    pub voice: String,
    pub config_sha256: String,
    pub espeak_data: String,
}

impl Contract {
    /// Whether the device can use these voice-name assets with its pinned speech data.
    pub fn supported(&self) -> bool {
        self.voice == "en_US-joe-medium"
            && self.config_sha256 == "9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56"
            && self.espeak_data == "064bc504821f5721"
    }
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
struct Manifest {
    format: u8,
    revision: String,
    #[serde(flatten)]
    contract: Contract,
    index: String,
    index_sha256: String,
    gz_bytes: u64,
    bytes: u64,
}

fn digest(s: &str) -> Option<String> {
    (s.len() == 64 && s.bytes().all(|c| c.is_ascii_hexdigit())).then(|| s.to_ascii_lowercase())
}

/// The first line of a voice-names index, bound to the published road index.
pub fn index_header(build: &str, road_sha: &str) -> Option<String> {
    if !index::safe_build(build) {
        return None;
    }
    let road_sha = digest(road_sha)?;
    Some(format!("# voice_names\t{FORMAT}\t{build}\t{road_sha}"))
}

/// The road and pronunciation manifest binding checked before opening an index.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReleaseId {
    build: String,
    road_sha: String,
    manifest: Manifest,
}

impl ReleaseId {
    pub fn from_current(current: &index::Current, contract: &Contract) -> Option<Self> {
        let mut manifest: Manifest = serde_json::from_value(current.voice_names.clone()?).ok()?;
        if manifest.format != FORMAT
            || &manifest.contract != contract
            || !index::safe_build(&manifest.revision)
            || !manifest.index.split('/').all(index::safe_build)
            || !manifest.index.starts_with("voice-names/")
            || !manifest.index.ends_with("/index.tsv.gz")
            || !(1..=MAX_INDEX_BYTES).contains(&manifest.bytes)
            || !(1..=MAX_INDEX_GZ).contains(&manifest.gz_bytes)
        {
            return None;
        }
        manifest.index_sha256 = digest(&manifest.index_sha256)?;
        Some(Self {
            build: current.build.clone(),
            road_sha: digest(&current.index_sha256)?,
            manifest,
        })
    }

    fn same_index(&self, other: &Self) -> bool {
        self.build == other.build
            && self.road_sha == other.road_sha
            && self.manifest.index_sha256 == other.manifest.index_sha256
            && self.manifest.bytes == other.manifest.bytes
            && self.manifest.gz_bytes == other.manifest.gz_bytes
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShardRef {
    cell: u64,
    bytes: u64,
    sha: String,
    gz: u64,
    gz_sha: String,
}

/// A verified pronunciation index for one road build.
pub struct Release {
    id: ReleaseId,
    shards: BTreeMap<u64, ShardRef>,
    index_gz: Vec<u8>,
    current: index::Current,
}

fn verified_gzip(gz: &[u8], gz_bytes: u64, sha: &str, bytes: u64) -> Option<Vec<u8>> {
    if gz.len() as u64 != gz_bytes || sha256_hex(gz) != sha {
        return None;
    }
    let mut reader = flate2::bufread::GzDecoder::new(gz);
    let mut raw = Vec::new();
    reader.by_ref().take(bytes + 1).read_to_end(&mut raw).ok()?;
    (raw.len() as u64 == bytes && reader.get_ref().is_empty()).then_some(raw)
}

impl Release {
    pub fn parse(id: ReleaseId, current: index::Current, gz: Vec<u8>) -> Option<Self> {
        let m = &id.manifest;
        let raw = verified_gzip(&gz, m.gz_bytes, &m.index_sha256, m.bytes)?;
        let mut lines = std::str::from_utf8(&raw).ok()?.lines();
        // The packer's sorted TSV rows follow this release header, including on an empty release.
        let header = index_header(&id.build, &id.road_sha)?;
        if lines.next()? != header {
            return None;
        }
        let mut shards = BTreeMap::new();
        let mut objects = HashSet::new();
        for line in lines {
            let fields: Vec<_> = line.splitn(6, '\t').collect();
            let [cell, bytes, sha, gz, gz_sha] = fields.as_slice() else {
                return None;
            };
            let cell = cell.parse::<u64>().ok()?;
            let bytes = bytes.parse::<u64>().ok()?;
            let gz = gz.parse::<u64>().ok()?;
            let gz_sha = digest(gz_sha)?;
            if cell >= CELL_COUNT
                || shards.last_key_value().is_some_and(|(&previous, _)| cell <= previous)
                || !(1..=MAX_SHARD_BYTES).contains(&bytes)
                || !(1..=MAX_SHARD_GZ).contains(&gz)
                || !objects.insert(gz_sha.clone())
            {
                return None;
            }
            shards.insert(
                cell,
                ShardRef {
                    cell,
                    bytes,
                    sha: digest(sha)?,
                    gz,
                    gz_sha,
                },
            );
        }
        Some(Self {
            id,
            shards,
            index_gz: gz,
            current,
        })
    }

    pub fn shard(&self, cell: u64) -> Option<&ShardRef> {
        self.shards.get(&cell)
    }
}

fn joe_symbols() -> (&'static str, &'static str) {
    // Line one is the speech alphabet. Line two is stress, length and other modifiers.
    let mut lines = include_str!("voice_names/joe_symbols.txt").lines();
    (lines.next().unwrap(), lines.next().unwrap())
}

/// Accept Joe-compatible phones, with a speech symbol in each space-separated unit.
pub fn valid_ipa(ipa: &str) -> bool {
    let (letters, modifiers) = joe_symbols();
    ipa.len() <= 256
        && ipa.split(' ').all(|unit| {
            unit.chars().any(|c| letters.contains(c))
                && unit.chars().all(|c| letters.contains(c) || modifiers.contains(c))
        })
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Road,
    Place,
    Both,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum Source {
    Osm,
    Model,
}

#[derive(Deserialize)]
struct Shard {
    format: u8,
    cell: u64,
    rows: Vec<(Kind, String, String, Source)>,
}

type Dictionary = HashMap<String, Vec<(Kind, String, Source)>>;

impl ShardRef {
    pub fn verify(&self, gz: &[u8]) -> Option<Vec<u8>> {
        let raw = verified_gzip(gz, self.gz, &self.gz_sha, self.bytes)?;
        self.parse(&raw)?;
        Some(raw)
    }

    fn parse(&self, raw: &[u8]) -> Option<Dictionary> {
        if raw.len() as u64 != self.bytes || sha256_hex(raw) != self.sha {
            return None;
        }
        let shard: Shard = serde_json::from_slice(raw).ok()?;
        if shard.format != FORMAT || shard.cell != self.cell || shard.rows.is_empty() || shard.rows.len() > MAX_SHARD_ROWS {
            return None;
        }
        let mut dict = Dictionary::new();
        for (kind, name, ipa, source) in shard.rows {
            if !valid_key(&name) || !valid_ipa(&ipa) {
                return None;
            }
            let options = dict.entry(name).or_default();
            if options.iter().any(|(k, _, _)| *k == kind) {
                return None;
            }
            options.push((kind, ipa, source));
        }
        Some(dict)
    }
}

fn pronunciation(options: &[(Kind, String, Source)], kind: Kind) -> Option<&str> {
    let matching = || options.iter().filter(|(k, _, _)| *k == kind || *k == Kind::Both);
    let prefer_osm = matching().any(|(_, _, s)| *s == Source::Osm);
    let mut ipas = matching()
        .filter(|(_, _, source)| !prefer_osm || *source == Source::Osm)
        .map(|(_, ipa, _)| ipa.as_str());
    let first = ipas.next()?;
    ipas.all(|ipa| ipa == first).then_some(first)
}

fn visit_spans(text: &str, mut visit: impl FnMut(usize, usize, usize)) {
    // Normalize apostrophes before finding the boundaries, retaining offsets into the original text.
    // The substitute is one code point, but can have a different UTF-8 width.
    let mut offsets = Vec::new();
    let probe: String = text
        .char_indices()
        .map(|(i, c)| {
            offsets.push(i);
            apostrophe(c)
        })
        .collect();
    offsets.push(text.len());

    let mut tokens = Vec::new();
    let mut original = 0;
    for part in probe.split_word_bounds() {
        let end = original + part.chars().count();
        if part.chars().any(|c| c.is_alphanumeric()) || part.chars().all(is_combining_mark) {
            tokens.push((offsets[original], offsets[end]));
        }
        original = end;
    }

    for (i, &(start, _)) in tokens.iter().enumerate() {
        for (extra, &(_, end)) in tokens[i..].iter().enumerate() {
            // Normalization can shorten the UTF-8 representation (NFC and apostrophes).
            if end - start > MAX_KEY_BYTES * 4 {
                break;
            }
            visit(extra, start, end);
        }
    }
}

/// Dictionary keys the device can match in this name, using its word boundaries.
pub fn span_keys(text: &str) -> Vec<String> {
    let mut keys = Vec::new();
    visit_spans(text, |_, start, end| keys.push(key(&text[start..end])));
    keys
}

fn matches<'a>(dict: &'a Dictionary, kind: Kind, text: &str) -> Vec<(usize, usize, &'a str)> {
    let mut found = Vec::new();
    visit_spans(text, |extra, start, end| {
        if let Some(ipa) = dict
            .get(&key(&text[start..end]))
            .and_then(|options| pronunciation(options, kind))
        {
            found.push((extra, start, end, ipa));
        }
    });
    found.sort_by_key(|&(extra, start, _, _)| (std::cmp::Reverse(extra), start));
    let mut chosen = Vec::new();
    for (_, start, end, ipa) in found {
        if !chosen.iter().any(|&(a, b, _)| a < end && start < b) {
            chosen.push((start, end, ipa));
        }
    }
    chosen.sort_by_key(|&(start, _, _)| start);
    chosen
        .into_iter()
        .map(|(a, b, ipa)| (text[..a].encode_utf16().count(), text[..b].encode_utf16().count(), ipa))
        .collect()
}
