//! Idaho name inventory and deterministic cell packer.
use flate2::{write::GzEncoder, Compression};
use osmpbf::{Element, ElementReader};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{collections::{BTreeMap, BTreeSet, HashMap, HashSet}, fs::File, io::{BufRead, BufReader, BufWriter, Write}};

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
#[derive(Deserialize)] struct Decision { cell:u64, scope:String, key:String, ipa:String, source:String }
#[derive(Serialize)] struct Shard { format:u8, cell:u64, rows:Vec<(String,String,String,String)> }
fn pack(input:&str,dir:&str,index:&str)->Result<(),String>{
    std::fs::create_dir_all(dir).map_err(|e|e.to_string())?;let f=File::open(input).map_err(|e|e.to_string())?;let mut shards=BTreeMap::<u64,Vec<(String,String,String,String)>>::new();
    for l in BufReader::new(f).lines(){
        let d:Decision=serde_json::from_str(&l.map_err(|e|e.to_string())?).map_err(|e|e.to_string())?;
        if !matches!(d.scope.as_str(),"road"|"place"|"both") || !matches!(d.source.as_str(),"osm"|"model") || d.key.trim().is_empty() || !valid_ipa(&d.ipa) {
            return Err(format!("invalid decision for cell {}",d.cell));
        }
        shards.entry(d.cell).or_default().push((d.scope,d.key,d.ipa,d.source));
    }
    let mut ix=BufWriter::new(File::create(index).map_err(|e|e.to_string())?);
    for (cell,mut input_rows) in shards {
        input_rows.sort();
        let mut rows=Vec::new();let mut start=0;
        while start<input_rows.len(){
            let mut end=start+1;
            while end<input_rows.len() && input_rows[end].0==input_rows[start].0 && input_rows[end].1==input_rows[start].1 {end+=1;}
            let first=&input_rows[start];
            if input_rows[start..end].iter().all(|row|row.2==first.2){
                let source=if input_rows[start..end].iter().any(|row|row.3=="osm"){"osm"}else{"model"};
                rows.push((first.0.clone(),first.1.clone(),first.2.clone(),source.to_string()));
            }
            start=end;
        }
        if rows.is_empty(){continue;}
        let raw=serde_json::to_vec(&Shard{format:1,cell,rows}).map_err(|e|e.to_string())?;let mut gz=GzEncoder::new(Vec::new(),Compression::default());gz.write_all(&raw).map_err(|e|e.to_string())?;let bytes=gz.finish().map_err(|e|e.to_string())?;let sha=hex(&Sha256::digest(&raw));let gzsha=hex(&Sha256::digest(&bytes));let path=format!("{dir}/{gzsha}.json.gz");std::fs::write(&path,&bytes).map_err(|e|e.to_string())?;writeln!(ix,"{cell}\t{}\t{sha}\t{}\t{gzsha}",raw.len(),bytes.len()).map_err(|e|e.to_string())?;
    }
    ix.flush().map_err(|e|e.to_string())?;Ok(())
}
fn valid_ipa(ipa:&str)->bool{
    const SYMBOLS:&str="abcdefghijklmnopqrstuvwxyzɑɐɒæʌɔəɜɛɪʊʃʒθðŋɹɾɻɫɡˈˌː̩̃ˑ";
    !ipa.is_empty() && ipa.len()<=256 && !ipa.chars().any(char::is_control) && ipa.split(' ').all(|unit|!unit.is_empty()&&unit.chars().all(|c|SYMBOLS.contains(c)))
}
fn hex(b:&[u8])->String{b.iter().map(|x|format!("{x:02x}")).collect()}
fn main(){let a:Vec<String>=std::env::args().collect();let r=match a.get(1).map(String::as_str){Some("extract") if a.len()==5 && a[3]=="--out"=>extract(&a[2],&a[4]),Some("pack") if a.len()==5=>pack(&a[2],&a[3],&a[4]),_=>Err("usage: voice_names extract <idaho.pbf> --out <records.jsonl> | pack <decisions.jsonl> <shards-dir> <index.tsv>".into())};if let Err(e)=r{eprintln!("voice_names: {e}");std::process::exit(1)}}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::read::GzDecoder;
    use std::io::Read;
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
    fn pack_is_deterministic_and_sorted() {
        let root=std::env::temp_dir().join(format!("voice-pack-{}",std::process::id()));
        let _=std::fs::remove_dir_all(&root);std::fs::create_dir_all(&root).unwrap();
        let input=root.join("decisions.jsonl");
        std::fs::write(&input,"{\"cell\":2,\"scope\":\"place\",\"key\":\"boise\",\"ipa\":\"bˈɔɪsi\",\"source\":\"model\"}\n{\"cell\":1,\"scope\":\"place\",\"key\":\"coeur d'alene\",\"ipa\":\"kˈɔːɹ dəlˈeɪn\",\"source\":\"model\"}\n").unwrap();
        let a=root.join("a");let b=root.join("b");pack(input.to_str().unwrap(),a.to_str().unwrap(),root.join("ia").to_str().unwrap()).unwrap();pack(input.to_str().unwrap(),b.to_str().unwrap(),root.join("ib").to_str().unwrap()).unwrap();
        assert_eq!(std::fs::read(root.join("ia")).unwrap(),std::fs::read(root.join("ib")).unwrap());
        let ha:Vec<_>=std::fs::read_dir(a).unwrap().map(|x|{let x=x.unwrap();(x.file_name(),std::fs::read(x.path()).unwrap())}).collect();
        let hb:Vec<_>=std::fs::read_dir(b).unwrap().map(|x|{let x=x.unwrap();(x.file_name(),std::fs::read(x.path()).unwrap())}).collect();assert_eq!(ha,hb);let _=std::fs::remove_dir_all(root);
    }

    #[test]
    fn pack_omits_conflicting_keys_and_rejects_invalid_phones() {
        let root=std::env::temp_dir().join(format!("voice-conflict-{}",std::process::id()));
        let _=std::fs::remove_dir_all(&root);std::fs::create_dir_all(&root).unwrap();
        let input=root.join("decisions.jsonl");
        std::fs::write(&input,"{\"cell\":1,\"scope\":\"place\",\"key\":\"boise\",\"ipa\":\"bˈɔɪzi\",\"source\":\"model\"}\n{\"cell\":1,\"scope\":\"place\",\"key\":\"boise\",\"ipa\":\"bˈoʊzi\",\"source\":\"model\"}\n{\"cell\":1,\"scope\":\"place\",\"key\":\"coeur d'alene\",\"ipa\":\"kˌɔːɹ dəlˈeɪn\",\"source\":\"model\"}\n").unwrap();
        let shards=root.join("shards");pack(input.to_str().unwrap(),shards.to_str().unwrap(),root.join("index").to_str().unwrap()).unwrap();
        let path=std::fs::read_dir(&shards).unwrap().next().unwrap().unwrap().path();let mut raw=Vec::new();GzDecoder::new(File::open(path).unwrap()).read_to_end(&mut raw).unwrap();
        let parsed:serde_json::Value=serde_json::from_slice(&raw).unwrap();assert_eq!(parsed["rows"].as_array().unwrap().len(),1);assert_eq!(parsed["rows"][0][1],"coeur d'alene");
        let bad=root.join("bad.jsonl");std::fs::write(&bad,"{\"cell\":1,\"scope\":\"place\",\"key\":\"boise\",\"ipa\":\"boi!\",\"source\":\"model\"}\n").unwrap();
        assert!(pack(bad.to_str().unwrap(),root.join("bad").to_str().unwrap(),root.join("bad-index").to_str().unwrap()).is_err());let _=std::fs::remove_dir_all(root);
    }
}
