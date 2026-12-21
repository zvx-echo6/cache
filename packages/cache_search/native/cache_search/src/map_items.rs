use crate::ext::Ext;
use cache_places::geo::haversine_km;
use cache_places::map::PersonalHit;

fn words(s: &str) -> impl Iterator<Item = &str> {
    s.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty())
}

fn word_prefixes(needles: &[String], text: &str) -> bool {
    needles.iter().all(|needle| {
        words(text).any(|word| {
            if word.is_ascii() {
                word.get(..needle.len()).is_some_and(|p| p.eq_ignore_ascii_case(needle))
            } else {
                word.to_lowercase().starts_with(needle)
            }
        })
    })
}

impl Ext {
    pub(crate) fn search_map_items(&self, query: &str, centre: Option<(f64, f64)>) -> Vec<PersonalHit> {
        let needles: Vec<_> = words(query).map(str::to_lowercase).collect();
        if needles.is_empty() {
            return Vec::new();
        }
        let matches = |text: &str| word_prefixes(&needles, text);
        let mut hits = Vec::new();
        if let Some(notebook) = &self.notebook {
            match notebook.map_search(query) {
                Ok(entries) => hits.extend(entries.into_iter().map(|entry| {
                    let title = entry.title.or(entry.label);
                    let name_match = title.as_deref().is_some_and(matches);
                    let name = title.or_else(|| entry.preview.as_deref()
                        .and_then(|text| text.trim().lines().next()).map(str::trim)
                        .filter(|s| !s.is_empty()).map(str::to_string))
                        .unwrap_or_else(|| "Untitled entry".into());
                    PersonalHit {
                        key: format!("entry:{}", entry.id),
                        kind: if entry.template == "repeaters" { "repeater" } else { "entry" },
                        name_rank: if name_match { if entry.saved { 3 } else { 2 } } else { 0 },
                        name,
                        detail: entry.notebook,
                        lat: entry.lat,
                        lon: entry.lon,
                        bbox: entry.bbox,
                        hidden: entry.hidden,
                        pin_color: entry.pin_color,
                    }
                })),
                Err(e) => eprintln!("cache_search: could not read map notebook matches: {}", e.code),
            }
        }
        if let Some(map_data) = &self.map_data {
            // The core can keep at most eight. For layer candidates, name matches precede text
            // matches, and nearer precedes farther within each group.
            let score = |name, lat, lon| {
                let close = centre.map_or(0.5, |(la, lo)| (-haversine_km(la, lo, lat, lon) / 25.0).exp());
                if name { 1.0 + close } else { close }
            };
            match map_data.map_search(matches, score, 8) {
                Ok(items) => hits.extend(items.into_iter().map(|item| PersonalHit {
                    key: format!("item:{}", item.key),
                    kind: item.kind,
                    name_rank: u8::from(item.name_match),
                    name: item.name,
                    detail: item.detail,
                    lat: item.lat,
                    lon: item.lon,
                    bbox: item.bbox,
                    hidden: item.hidden,
                    pin_color: None,
                })),
                Err(e) => eprintln!("cache_search: could not read map layer matches: {}", e.code),
            }
        }
        hits
    }
}
