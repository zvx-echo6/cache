//! Idaho name inventory and deterministic cell packer.
use cache_regions::{
    index::Current,
    voice_names::{
        index_header, key, span_keys, valid_ipa, valid_key, Contract, Release, ReleaseId, CELL_COUNT, FORMAT,
        MAX_INDEX_BYTES, MAX_INDEX_GZ, MAX_KEY_BYTES, MAX_SHARD_BYTES, MAX_SHARD_GZ, MAX_SHARD_ROWS,
    },
};
use flate2::{read::GzDecoder, write::GzEncoder, Compression};
use osmpbf::{Element, ElementReader};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    fs::File,
    io::{BufRead, BufReader, BufWriter, Read, Write},
};
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Record { osm_type: String, id: i64, version: u32, label_key: String, label: String, kind: String, cells: Vec<u64>, tag_key: String, tag_value: String }
type OsmTags<'a> = Vec<(&'a str, &'a str)>;
type Position = (f64, f64);
type ParsedElement<'a> = (String, i64, u32, OsmTags<'a>, Vec<Position>);
struct PendingRelation { id:i64, version:u32, kind:String, labels:Vec<String>, tags:Vec<(String,String,String)>, ways:Vec<i64>, nodes:Vec<i64> }

fn cells(points: &[(f64,f64)]) -> Vec<u64> {
    let mut out = BTreeSet::new();
    for &(a,b) in points {
        out.insert(cache_regions::geo::tile_id(1,b,a));
    }
    for pair in points.windows(2) {
        let (a,b)=pair[0]; let (c,d)=pair[1];
        out.extend(cache_regions::geo::tiles_in_box(1,[b.min(d),a.min(c),b.max(d),a.max(c)]));
    }
    out.into_iter().collect()
}
fn label_tags(tags: &[(&str,&str)]) -> Vec<(String,String,String)> {
    let mut out=Vec::new();
    for &(key,value) in tags {
        if key.ends_with(":pronunciation") || key.ends_with("-fonipa") {
            let lk=if key.ends_with(":pronunciation") {
                key.strip_suffix(":pronunciation").unwrap_or("name").to_string()
            } else {
                let stem=key.strip_suffix("-fonipa").unwrap_or("name");
                if stem=="name" {"name".to_string()} else {stem.to_string()}
            };
            if let Some((_,label))=tags.iter().find(|(k,_)| *k==lk) { out.push((key.to_string(),label.trim().to_string(),value.trim().to_string())); }
        }
    }
    out
}
fn feature(tags: &[(&str,&str)]) -> Option<String> {
    if tags.iter().any(|(k,v)| *k=="type" && *v=="route") && tags.iter().any(|(k,_)|*k=="route") { return Some("route_relation".into()); }
    if tags.iter().any(|(k,v)| *k=="highway" && !matches!(*v,"services"|"rest_area"|"bus_stop")) { return Some("road".into()); }
    if tags.iter().any(|(k,_)|*k=="place") { return Some("place".into()); }
    if tags.iter().any(|(k,_)|*k=="natural") { return Some("natural".into()); }
    if tags.iter().any(|(k,_)|matches!(*k,"amenity"|"tourism"|"historic"|"leisure"|"man_made")) { return Some("poi".into()); }
    if tags.iter().any(|(k,_)|*k=="route") { return Some("route_other".into()); }
    None
}
fn extract(pbf:&str,out:&str)->Result<(),String>{
    let mut pos=HashMap::<i64,(f64,f64)>::new();
    let mut relation_way_ids=HashSet::new();
    let mut relations=Vec::<PendingRelation>::new();
    ElementReader::from_path(pbf).map_err(|e|e.to_string())?.for_each(|e|{match e {
        Element::Node(n)=>{pos.insert(n.id(),(n.lat(),n.lon()));},
        Element::DenseNode(n)=>{pos.insert(n.id(),(n.lat(),n.lon()));},
        Element::Relation(r)=>{
            let tags:Vec<(&str,&str)>=r.tags().collect();
            if let Some(kind)=feature(&tags){
                let labels:Vec<String>=tags.iter().filter(|(k,_)|*k=="name"||*k=="name:en").map(|(_,v)|v.trim().to_string()).filter(|v|!v.is_empty()).collect();
                let phonetic=label_tags(&tags);
                let mut ways=Vec::new();let mut nodes=Vec::new();
                for member in r.members(){match member.member_type{osmpbf::RelMemberType::Way=>{ways.push(member.member_id);relation_way_ids.insert(member.member_id);},osmpbf::RelMemberType::Node=>nodes.push(member.member_id),osmpbf::RelMemberType::Relation=>{}}}
                if !labels.is_empty()||!phonetic.is_empty(){relations.push(PendingRelation{id:r.id(),version:r.info().version().unwrap_or(0).max(0) as u32,kind,labels,tags:phonetic,ways,nodes});}
            }
        },
        _=>{}
    }}).map_err(|e|e.to_string())?;
    let mut records=Vec::<Record>::new();
    let mut member_way_cells=HashMap::<i64,Vec<u64>>::new();
    ElementReader::from_path(pbf).map_err(|e|e.to_string())?.for_each(|e|{
        let (typ,id,ver,tags,points):ParsedElement<'_>=match e {
            Element::Node(n)=>("node".into(),n.id(),n.info().version().unwrap_or(0).max(0) as u32,n.tags().collect(),vec![(n.lat(),n.lon())]),
            Element::DenseNode(n)=>("node".into(),n.id(),n.info().map(|i|i.version()).unwrap_or(0).max(0) as u32,n.tags().collect(),vec![(n.lat(),n.lon())]),
            Element::Way(w)=> {
                let id=w.id();let refs:Vec<i64>=w.refs().collect();let points:Vec<Position>=refs.iter().filter_map(|r|pos.get(r).copied()).collect();
                if relation_way_ids.contains(&id){member_way_cells.insert(id,cells(&points));}
                ("way".into(),id,w.info().version().unwrap_or(0).max(0) as u32,w.tags().collect(),points)
            },
            _=>return,
        };
        let Some(kind)=feature(&tags) else{return};
        let ls:Vec<String>=tags.iter().filter(|(k,_)|*k=="name"||*k=="name:en").map(|(_,v)|v.trim().to_string()).filter(|v|!v.is_empty()).collect();
        for label in ls { let key=cache_regions::voice_names::key(&label); let cc=cells(&points); if !cc.is_empty(){records.push(Record{osm_type:typ.clone(),id,version:ver,label_key:key,label,kind:kind.clone(),cells:cc,tag_key:String::new(),tag_value:String::new()});} }
        for (tag_key,label,tag_value) in label_tags(&tags) { if !label.is_empty(){records.push(Record{osm_type:typ.clone(),id,version:ver,label_key:cache_regions::voice_names::key(&label),label,kind:kind.clone(),cells:cells(&points),tag_key,tag_value});} }
    }).map_err(|e|e.to_string())?;
    let mut unresolved_relations=0usize;
    for relation in relations {
        let mut relation_cells=BTreeSet::new();
        for id in relation.ways { if let Some(ids)=member_way_cells.get(&id){relation_cells.extend(ids.iter().copied());} }
        for id in relation.nodes { if let Some((lat,lon))=pos.get(&id){relation_cells.insert(cache_regions::geo::tile_id(1,*lon,*lat));} }
        if relation_cells.is_empty(){unresolved_relations+=1;continue;}
        let cc:Vec<u64>=relation_cells.into_iter().collect();
        for label in relation.labels { records.push(Record{osm_type:"relation".into(),id:relation.id,version:relation.version,label_key:cache_regions::voice_names::key(&label),label,kind:relation.kind.clone(),cells:cc.clone(),tag_key:String::new(),tag_value:String::new()}); }
        for (tag_key,label,tag_value) in relation.tags { records.push(Record{osm_type:"relation".into(),id:relation.id,version:relation.version,label_key:cache_regions::voice_names::key(&label),label,kind:relation.kind.clone(),cells:cc.clone(),tag_key,tag_value}); }
    }
    records.sort_by(|a,b|(&a.label_key,&a.osm_type,a.id,&a.tag_key).cmp(&(&b.label_key,&b.osm_type,b.id,&b.tag_key)));
    let f=File::create(out).map_err(|e|e.to_string())?; let mut w=BufWriter::new(f);
    let mut words=BTreeMap::<String,BTreeSet<(String,i64)>>::new();
    let mut names=BTreeMap::<String,BTreeSet<(String,i64)>>::new();
    let mut objects=BTreeSet::new();
    let mut features=BTreeMap::<String,BTreeSet<(String,i64)>>::new();
    let mut tag_pairs=BTreeMap::<String,BTreeSet<(String,i64)>>::new();
    for r in &records {
        let object=(r.osm_type.clone(),r.id);
        names.entry(r.label_key.clone()).or_default().insert(object.clone());
        objects.insert(object.clone());
        features.entry(r.kind.clone()).or_default().insert(object.clone());
        if !r.tag_key.is_empty() { tag_pairs.entry(r.tag_key.clone()).or_default().insert(object.clone()); }
        for word in r.label.split_whitespace(){words.entry(cache_regions::voice_names::key(word)).or_default().insert(object.clone());}
        serde_json::to_writer(&mut w,r).map_err(|e|e.to_string())?;w.write_all(b"\n").map_err(|e|e.to_string())?;
    }
    w.flush().map_err(|e|e.to_string())?;
    let counts_path=format!("{out}.counts.json");
    let summary=serde_json::json!({
        "records":records.len(), "named_objects":objects.len(),
        "distinct_names":names.len(), "whole_names":names.iter().map(|(k,v)|(k,v.len())).collect::<BTreeMap<_,_>>(),
        "distinct_words":words.len(), "words":words.iter().map(|(k,v)|(k,v.len())).collect::<BTreeMap<_,_>>(),
        "features":features.iter().map(|(k,v)|(k,v.len())).collect::<BTreeMap<_,_>>(),
        "tag_pairs":tag_pairs.iter().map(|(k,v)|(k,v.len())).collect::<BTreeMap<_,_>>(), "unresolved_relations":unresolved_relations
    });
    std::fs::write(&counts_path,serde_json::to_vec_pretty(&summary).map_err(|e|e.to_string())?).map_err(|e|e.to_string())?;
    eprintln!("records={} distinct_names={} distinct_words={} named_objects={} tagged_objects={}",records.len(),names.len(),words.len(),objects.len(),tag_pairs.values().map(BTreeSet::len).sum::<usize>());
    Ok(())
}
#[derive(Deserialize)]
struct Decision {
    cell: u64,
    scope: String,
    key: String,
    ipa: String,
    source: String,
}

type Row = (String, String, String, String);

#[derive(Serialize)]
struct Shard {
    format: u8,
    cell: u64,
    rows: Vec<Row>,
}

fn gzip(raw: &[u8]) -> std::io::Result<Vec<u8>> {
    let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(raw)?;
    encoder.finish()
}

fn pack(input: &Path, dir: &Path, index: &Path, build: &str, road_sha: &str) -> Result<(), String> {
    let header = index_header(build, road_sha)
        .ok_or("expected a valid road build and a 64-digit road index SHA-256")?;
    let input = File::open(input).map_err(|e| e.to_string())?;
    let mut shards = BTreeMap::<u64, Vec<Row>>::new();
    for (line, contents) in BufReader::new(input).lines().enumerate() {
        let d: Decision = serde_json::from_str(&contents.map_err(|e| e.to_string())?)
            .map_err(|e| format!("line {}: {e}", line + 1))?;
        let name = key(&d.key);
        if name.len() > MAX_KEY_BYTES {
            return Err(format!(
                "line {}: normalized key in cell {} exceeds {MAX_KEY_BYTES} bytes",
                line + 1,
                d.cell,
            ));
        }
        if d.cell >= CELL_COUNT
            || !matches!(d.scope.as_str(), "road" | "place" | "both")
            || !matches!(d.source.as_str(), "osm" | "model")
            || !valid_key(&name)
            || !valid_ipa(&d.ipa)
        {
            return Err(format!("line {}: invalid decision for cell {}", line + 1, d.cell));
        }
        shards.entry(d.cell).or_default().push((d.scope, name, d.ipa, d.source));
    }

    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let mut ix = format!("{header}\n").into_bytes();
    for (cell, mut input_rows) in shards {
        input_rows.sort();
        let mut rows = Vec::new();
        for group in input_rows.chunk_by(|a, b| a.0 == b.0 && a.1 == b.1) {
            let (scope, name, ipa, _) = &group[0];
            if group.iter().all(|row| row.2 == *ipa) {
                let source = if group.iter().any(|row| row.3 == "osm") { "osm" } else { "model" };
                rows.push((scope.clone(), name.clone(), ipa.clone(), source.into()));
            }
        }
        if rows.is_empty() {
            continue;
        }
        // An index can address only one shard per cell.
        if rows.len() > MAX_SHARD_ROWS {
            return Err(format!("cell {cell} exceeds {MAX_SHARD_ROWS} shard rows"));
        }
        let raw = serde_json::to_vec(&Shard { format: FORMAT, cell, rows }).map_err(|e| e.to_string())?;
        if raw.len() as u64 > MAX_SHARD_BYTES {
            return Err(format!("cell {cell} exceeds {MAX_SHARD_BYTES} uncompressed shard bytes"));
        }
        let bytes = gzip(&raw).map_err(|e| e.to_string())?;
        if bytes.len() as u64 > MAX_SHARD_GZ {
            return Err(format!("cell {cell} exceeds {MAX_SHARD_GZ} gzip shard bytes"));
        }
        let sha = format!("{:x}", Sha256::digest(&raw));
        let gz_sha = format!("{:x}", Sha256::digest(&bytes));
        std::fs::write(dir.join(format!("{gz_sha}.json.gz")), &bytes).map_err(|e| e.to_string())?;
        writeln!(ix, "{cell}\t{}\t{sha}\t{}\t{gz_sha}", raw.len(), bytes.len()).map_err(|e| e.to_string())?;
    }
    if ix.len() as u64 > MAX_INDEX_BYTES {
        return Err(format!("index exceeds {MAX_INDEX_BYTES} uncompressed bytes"));
    }
    let ix_gz = gzip(&ix).map_err(|e| e.to_string())?;
    if ix_gz.len() as u64 > MAX_INDEX_GZ {
        return Err(format!("index exceeds {MAX_INDEX_GZ} gzip bytes"));
    }
    std::fs::write(index, ix_gz).map_err(|e| e.to_string())
}

#[derive(Serialize)]
struct VerifiedShard {
    cell: u64,
    bytes: usize,
    gz_bytes: usize,
    rows: usize,
    file: String,
}

fn verify(
    roads: &Path,
    index: &Path,
    objects: &Path,
    revision: &str,
    contract: Contract,
) -> Result<serde_json::Value, String> {
    if !contract.supported() {
        return Err("device does not support this Joe voice contract".into());
    }
    let mut current: Current = serde_json::from_reader(File::open(roads).map_err(|e| e.to_string())?)
        .map_err(|e| e.to_string())?;
    current.check_routing()?;
    let index_gz = std::fs::read(index).map_err(|e| e.to_string())?;
    if index_gz.len() as u64 > MAX_INDEX_GZ {
        return Err("compressed index exceeds the device limit".into());
    }
    let mut tsv = String::new();
    GzDecoder::new(index_gz.as_slice())
        .take(MAX_INDEX_BYTES + 1)
        .read_to_string(&mut tsv)
        .map_err(|e| e.to_string())?;
    let manifest = json!({
        "format": FORMAT,
        "revision": revision,
        "voice": contract.voice,
        "config_sha256": contract.config_sha256,
        "espeak_data": contract.espeak_data,
        "index": format!("voice-names/{revision}/index.tsv.gz"),
        "index_sha256": format!("{:x}", Sha256::digest(&index_gz)),
        "gz_bytes": index_gz.len(),
        "bytes": tsv.len(),
    });
    current.voice_names = Some(manifest.clone());
    let id = ReleaseId::from_current(&current, &contract)
        .ok_or("device rejected the names manifest metadata")?;
    let road_build = current.build.clone();
    let road_index_sha256 = current.index_sha256.clone();
    let release = Release::parse(id, current, index_gz).ok_or("device rejected the names index")?;

    let mut shards = Vec::new();
    for line in tsv.lines().skip(1) {
        // Release::parse already checked the row fields, cell and hash.
        let cell = line.split('\t').next().unwrap().parse::<u64>().unwrap();
        let hash = line.rsplit('\t').next().unwrap().to_ascii_lowercase();
        let file = format!("{hash}.json.gz");
        let gz = std::fs::read(objects.join(&file)).map_err(|e| format!("{file}: {e}"))?;
        let raw = release.shard(cell).unwrap().verify(&gz)
            .ok_or_else(|| format!("device rejected shard for cell {cell}: {file}"))?;
        let shard: serde_json::Value = serde_json::from_slice(&raw).map_err(|e| e.to_string())?;
        shards.push(VerifiedShard {
            cell,
            bytes: raw.len(),
            gz_bytes: gz.len(),
            rows: shard["rows"].as_array().unwrap().len(),
            file,
        });
    }
    let mut expected_files: Vec<_> = shards.iter().map(|shard| shard.file.as_str()).collect();
    expected_files.sort();
    let mut actual_files = std::fs::read_dir(objects).map_err(|e| e.to_string())?
        .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
        .collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())?;
    actual_files.sort();
    if expected_files != actual_files {
        return Err("shard directory contents do not match the verified index".into());
    }
    Ok(json!({
        "road_build": road_build,
        "road_index_sha256": road_index_sha256,
        "voice_names": manifest,
        "shard_count": shards.len(),
        "shard_bytes": shards.iter().map(|shard| shard.bytes).sum::<usize>(),
        "shard_gz_bytes": shards.iter().map(|shard| shard.gz_bytes).sum::<usize>(),
        "rows": shards.iter().map(|shard| shard.rows).sum::<usize>(),
        "largest_raw": shards.iter().max_by_key(|shard| shard.bytes),
        "largest_gzip": shards.iter().max_by_key(|shard| shard.gz_bytes),
        "shards": shards,
    }))
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let result = match args.as_slice() {
        [_, cmd, pbf, flag, out] if cmd == "extract" && flag == "--out" => extract(pbf, out),
        [_, cmd, input, dir, index, build, road_sha] if cmd == "pack" => {
            pack(input.as_ref(), dir.as_ref(), index.as_ref(), build, road_sha)
        }
        [_, cmd, outline] if cmd == "coverage" => {
            std::fs::read(outline).map_err(|e| e.to_string())
                .and_then(|bytes| serde_json::from_slice(&bytes).map_err(|e| e.to_string()))
                .and_then(|geometry| cache_regions::geo::Shape::parse(&geometry))
                .map(|shape| println!("{}", json!(shape.tiles(1))))
        }
        [_, cmd] if cmd == "keys" => {
            serde_json::from_reader::<_, Vec<String>>(std::io::stdin().lock())
                .map_err(|e| e.to_string())
                .map(|names| {
                    let keys: Vec<_> = names.iter().map(|name| device_key(name)).collect();
                    println!("{}", json!(keys));
                })
        }
        [_, cmd] if cmd == "span-keys" => {
            serde_json::from_reader::<_, Vec<String>>(std::io::stdin().lock())
                .map_err(|e| e.to_string())
                .map(|names| {
                    let keys: Vec<_> = names.iter().map(|name| span_keys(name)).collect();
                    println!("{}", json!(keys));
                })
        }
        [_, cmd, roads, index, objects, revision, config_sha256, espeak_data] if cmd == "verify" => {
            verify(roads.as_ref(), index.as_ref(), objects.as_ref(), revision, Contract {
                voice: "en_US-joe-medium".into(),
                config_sha256: config_sha256.clone(),
                espeak_data: espeak_data.clone(),
            }).map(|summary| println!("{summary:#}"))
        }
        _ => Err(concat!(
            "usage: voice_names extract <idaho.pbf> --out <records.jsonl> | coverage <outline.geojson> | keys | span-keys | ",
            "pack <decisions.jsonl> <shards-dir> <index.tsv.gz> <road-build> <road-index-sha256> | ",
            "verify <road-current.json> <index.tsv.gz> <shards-dir> <revision> <joe-config-sha256> <espeak-data>",
        ).into()),
    };
    if let Err(error) = result {
        eprintln!("voice_names: {error}");
        std::process::exit(1);
    }
}

fn device_key(name: &str) -> serde_json::Value {
    let normalized = key(name);
    json!({"key": normalized, "bytes": normalized.len(), "valid": valid_key(&normalized)})
}

#[cfg(test)]
mod tests {
    use super::*;

    const BUILD: &str = "roads-2026-12-15";
    const ROAD_SHA: &str = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789";

    #[test]
    fn reports_utf8_length_after_device_key_normalization() {
        assert_eq!(
            device_key("  CŒUR D’Alene  "),
            json!({"key": "cœur d'alene", "bytes": 13, "valid": true}),
        );
        let boundary = "é".repeat(MAX_KEY_BYTES / 2);
        assert_eq!(device_key(&format!(" {boundary} "))["valid"], true);
        assert_eq!(device_key(&format!("{boundary}a"))["valid"], false);
    }

    struct PackFiles {
        root: std::path::PathBuf,
    }

    impl PackFiles {
        fn new(name: &str) -> Self {
            let root = std::env::temp_dir().join(format!("voice-pack-{}-{name}", std::process::id()));
            std::fs::create_dir(&root).unwrap();
            Self { root }
        }

        fn pack(&self, decisions: &str, output: &str) -> Result<(), String> {
            let input = self.root.join("decisions.jsonl");
            let dir = self.root.join(output);
            std::fs::write(&input, decisions).unwrap();
            pack(&input, &dir, &dir.join("index.tsv.gz"), BUILD, &ROAD_SHA.to_ascii_uppercase())
        }
    }

    impl Drop for PackFiles {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    #[test]
    fn pronunciation_tags_pair_with_their_own_language_label() {
        let tags=[("name","Coeur d'Alene"),("name:pronunciation","kɔɹ dəlɛn"),("name:en","Coeur d'Alene"),("name:en:pronunciation","kɔɹ dəlɛn"),("name:en-fonipa","kɔɹ dəlɛn"),("name:fr","Cœur d’Alène"),("name:fr-fonipa","koer dalen")];
        let got=label_tags(&tags);
        assert_eq!(got,vec![
            ("name:pronunciation".into(),"Coeur d'Alene".into(),"kɔɹ dəlɛn".into()),
            ("name:en:pronunciation".into(),"Coeur d'Alene".into(),"kɔɹ dəlɛn".into()),
            ("name:en-fonipa".into(),"Coeur d'Alene".into(),"kɔɹ dəlɛn".into()),
            ("name:fr-fonipa".into(),"Cœur d’Alène".into(),"koer dalen".into()),
        ]);
    }
    #[test]
    fn a_way_segment_across_a_degree_boundary_selects_both_cells() {
        assert_eq!(cells(&[(43.99,-116.5),(44.01,-116.5)]).len(),2);
    }
    #[test]
    fn route_relations_are_counted_separately() {
        assert_eq!(feature(&[("type","route"),("route","road"),("name","US Route 20")]).as_deref(),Some("route_relation"));
    }
    #[test]
    fn named_features_have_auditable_categories() {
        assert_eq!(feature(&[("highway","residential")]).as_deref(),Some("road"));
        assert_eq!(feature(&[("place","city")]).as_deref(),Some("place"));
        assert_eq!(feature(&[("amenity","hospital")]).as_deref(),Some("poi"));
        assert_eq!(feature(&[("natural","waterfall")]).as_deref(),Some("natural"));
        assert_eq!(feature(&[("route","shuttle")]).as_deref(),Some("route_other"));
    }
    #[test]
    fn pack_is_deterministic_and_passes_the_device_verifiers() {
        let files = PackFiles::new("release");
        let decisions = concat!(
            "{\"cell\":2,\"scope\":\"place\",\"key\":\"Boise\",\"ipa\":\"bˈɔɪsi\",\"source\":\"model\"}\n",
            "{\"cell\":1,\"scope\":\"road\",\"key\":\"  Coeur D’Alene  \",\"ipa\":\"kˈɔːɹ dəlˈeɪn\",\"source\":\"model\"}\n",
            "{\"cell\":1,\"scope\":\"road\",\"key\":\"coeur d'alene\",\"ipa\":\"kˈɔːɹ dəlˈeɪn\",\"source\":\"osm\"}\n",
        );
        files.pack(decisions, "a").unwrap();
        let reversed = decisions.lines().rev().collect::<Vec<_>>().join("\n");
        files.pack(&reversed, "b").unwrap();
        let a = files.root.join("a");
        let b = files.root.join("b");
        let gz = std::fs::read(a.join("index.tsv.gz")).unwrap();
        assert_eq!(gz, std::fs::read(b.join("index.tsv.gz")).unwrap());
        let mut tsv = String::new();
        GzDecoder::new(gz.as_slice()).read_to_string(&mut tsv).unwrap();
        let contract = Contract {
            voice: "en_US-joe-medium".into(),
            config_sha256: "9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56".into(),
            espeak_data: "064bc504821f5721".into(),
        };
        let current: Current = serde_json::from_value(json!({
            "format": 1, "build": BUILD, "index": format!("{BUILD}/index.tsv.gz"), "index_sha256": ROAD_SHA,
            "voice_names": {
                "format": 1, "revision": "id-001", "index": "voice-names/id-001/index.tsv.gz",
                "voice": contract.voice, "config_sha256": contract.config_sha256, "espeak_data": contract.espeak_data,
                "index_sha256": format!("{:x}", Sha256::digest(&gz)), "bytes": tsv.len(), "gz_bytes": gz.len(),
            },
        })).unwrap();
        let release = Release::parse(ReleaseId::from_current(&current, &contract).unwrap(), current, gz).unwrap();
        let mut cells = Vec::new();
        for row in tsv.lines().skip(1) {
            let cell = row.split('\t').next().unwrap().parse().unwrap();
            let file = format!("{}.json.gz", row.rsplit('\t').next().unwrap());
            let object = std::fs::read(a.join(&file)).unwrap();
            assert_eq!(object, std::fs::read(b.join(file)).unwrap());
            let raw = release.shard(cell).unwrap().verify(&object).unwrap();
            let decoded: serde_json::Value = serde_json::from_slice(&raw).unwrap();
            if cell == 1 {
                assert_eq!(decoded["rows"], json!([["road", "coeur d'alene", "kˈɔːɹ dəlˈeɪn", "osm"]]));
            }
            cells.push(cell);
        }
        assert_eq!(cells, [1, 2]);
    }

    #[test]
    fn pack_omits_conflicting_keys_and_rejects_invalid_phones() {
        let files = PackFiles::new("conflicts");
        let decisions = concat!(
            "{\"cell\":1,\"scope\":\"place\",\"key\":\"Boise\",\"ipa\":\"bˈɔɪzi\",\"source\":\"model\"}\n",
            "{\"cell\":1,\"scope\":\"place\",\"key\":\"boise\",\"ipa\":\"bˈoʊzi\",\"source\":\"model\"}\n",
            "{\"cell\":1,\"scope\":\"place\",\"key\":\"coeur d'alene\",\"ipa\":\"kˌɔːɹ dəlˈeɪn\",\"source\":\"model\"}\n",
        );
        files.pack(decisions, "ok").unwrap();
        let path = std::fs::read_dir(files.root.join("ok")).unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| path.file_name().unwrap() != "index.tsv.gz")
            .unwrap();
        let parsed: serde_json::Value = serde_json::from_reader(GzDecoder::new(File::open(path).unwrap())).unwrap();
        assert_eq!(parsed["rows"], json!([["place", "coeur d'alene", "kˌɔːɹ dəlˈeɪn", "model"]]));
        let bad = json!({"cell":1, "scope":"place", "key":"boise", "ipa":"ˈ", "source":"model"});
        assert!(files.pack(&bad.to_string(), "bad").unwrap_err().contains("invalid decision"));
    }

    #[test]
    fn pack_rejects_rows_and_shards_above_device_limits() {
        let files = PackFiles::new("limits");
        let make_row = |name: &str, ipa: &str| {
            json!({"cell":1, "scope":"place", "key":name, "ipa":ipa, "source":"model"}).to_string()
        };
        let long_key = make_row(&"é".repeat(MAX_KEY_BYTES / 2 + 1), "a");
        assert!(files.pack(&long_key, "key").unwrap_err().contains("normalized key"));
        files.pack(&make_row(&"é".repeat(MAX_KEY_BYTES / 2), "a"), "key-boundary").unwrap();
        let mut rows = (0..=MAX_SHARD_ROWS)
            .map(|i| make_row(&format!("name {i}"), "a"))
            .collect::<Vec<_>>();
        assert_eq!(files.pack(&rows.join("\n"), "rows").unwrap_err(), "cell 1 exceeds 16384 shard rows");
        rows.pop();
        files.pack(&rows.join("\n"), "rows-boundary").unwrap();
        let long_ipa = "a".repeat(256);
        let raw = (0..8_192)
            .map(|i| make_row(&format!("name {i}"), &long_ipa))
            .collect::<Vec<_>>().join("\n");
        assert_eq!(files.pack(&raw, "raw").unwrap_err(), "cell 1 exceeds 2097152 uncompressed shard bytes");

        // Vary the text and phones enough to exceed the gzip cap within the raw cap.
        let mut state = 1u64;
        let mut sample = |alphabet: &[u8], len| {
            (0..len).map(|_| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                alphabet[(state % alphabet.len() as u64) as usize] as char
            }).collect::<String>()
        };
        let gzip = (0..3_900).map(|_| {
            let name = sample(b"abcdefghijklmnopqrstuvwxyz0123456789", 256);
            make_row(&name, &sample(b"abcdefghijklmnopqrstuvwxyz", 220))
        }).collect::<Vec<_>>().join("\n");
        assert_eq!(files.pack(&gzip, "gzip").unwrap_err(), "cell 1 exceeds 1048576 gzip shard bytes");
        for dir in ["key", "rows", "raw", "gzip"] {
            assert!(!files.root.join(dir).join("index.tsv.gz").exists());
        }
    }
}
