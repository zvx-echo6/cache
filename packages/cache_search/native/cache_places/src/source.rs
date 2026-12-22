//! The shared place resolver over the installed packs, with forward lookup and nearest-place queries.

use crate::geo::haversine_km;
use crate::geocoder::{GeoHit, HitKind, EXACT_NAME_MATCH, GOOD_NAME_MATCH, NAMED_PLACE_CANDIDATES};
use crate::nearby::{installed_categories, ranked, MAX_KM};
use crate::kind::shown;
use crate::feed::{FeedSlot, TOOL_PREPARE_WAIT};
use crate::pack::{Pack, PackSet, PlaceRow};
use crate::Geocoder as PackGeo;
use cache_tool::places::{Geocoder, GeocodeAnswer, GeocodeQuery, NearestQuery, PlaceDetails, PlaceMatch, PlaceSource, ResolvedPlace};
use cache_tool::ToolError;
use std::sync::Arc;

pub struct PackPlaceSource {
    packs: Arc<PackSet>,
    geo: Arc<dyn PackGeo>,
    feed: FeedSlot,
}

impl PackPlaceSource {
    pub fn new(packs: Arc<PackSet>, geo: Arc<dyn PackGeo>) -> PackPlaceSource {
        PackPlaceSource { packs, geo, feed: FeedSlot::default() }
    }

    /// The feed that fetches the places tiles around a `to_type` search's start first (the places core's).
    pub fn with_feed(mut self, feed: FeedSlot) -> PackPlaceSource {
        self.feed = feed;
        self
    }

    fn resolved_place(hit: GeoHit, packs: &[Arc<Pack>]) -> ResolvedPlace {
        let state_name = hit.state.as_deref().and_then(|code| {
            packs.iter().flat_map(|p| p.states.iter()).find(|s| s.code.eq_ignore_ascii_case(code)).map(|s| s.name.clone())
        });
        ResolvedPlace {
            name: hit.label,
            lat: hit.lat,
            lon: hit.lon,
            state: hit.state,
            state_name,
            county: hit.county,
            country: hit.country,
        }
    }
}

fn from_row(packs: &[Arc<Pack>], r: &PlaceRow, title: &str, from: Option<(f64, f64)>) -> PlaceMatch {
    // An unnamed place is called by its kind ("Drinking water tap"), not by the category's bare title.
    let mut m = PlaceMatch::new(shown(packs, r, title).name, r.lat, r.lon);
    m.kind = r.category.clone().or_else(|| r.kind.clone());
    m.street = r.street.clone();
    m.locality = r.locality.clone();
    m.county = r.county.clone();
    m.state = r.state.clone();
    m.distance_km = from.map(|(la, lo)| haversine_km(la, lo, r.lat, r.lon));
    m.osm_category = crate::geocoder::osm_category(r);
    m.details = Some(PlaceDetails { phone: r.phone.clone(), website: r.website.clone(), hours: r.hours.clone() });
    m.arrival = r.arrival;
    m.about = crate::about::about_of(r.about.as_deref(), r.summary.as_deref());
    m.wikipedia = crate::about::wikipedia_of(r.wikipedia_title.as_deref());
    m
}

impl Geocoder for PackPlaceSource {
    /// The pack's best match for the text: the shared geocoder's `forward`, which also takes a town with a
    /// typing slip in it when nothing fits the name well.
    fn resolve(&self, text: &str, near: Option<(f64, f64)>) -> Option<(String, f64, f64)> {
        let text = text.trim();
        if text.is_empty() || self.packs.current().is_empty() {
            return None;
        }
        let hit = self.geo.forward(text, near, 1).into_iter().next()?;
        Some((hit.label, hit.lat, hit.lon))
    }

    /// `resolve`, with the state, county and country the hit's pack row has, and the state's name from the pack's state list.
    fn resolve_full(&self, text: &str, near: Option<(f64, f64)>) -> Option<ResolvedPlace> {
        let text = text.trim();
        if text.is_empty() {
            return None;
        }
        let packs = self.packs.current();
        if packs.is_empty() {
            return None;
        }
        let hit = self.geo.forward(text, near, 1).into_iter().next()?;
        Some(Self::resolved_place(hit, &packs))
    }

    fn resolve_named(&self, text: &str, near: Option<(f64, f64)>) -> Option<ResolvedPlace> {
        let packs = self.packs.current();
        // Keep town corrections and street interpolation. A partial hit on a business is not a named forecast location.
        let hit = self.geo.forward(text, near, NAMED_PLACE_CANDIDATES).into_iter().find(|hit| {
            hit.name_match >= EXACT_NAME_MATCH
                || (hit.kind != HitKind::Place && hit.name_match >= GOOD_NAME_MATCH)
        })?;
        Some(Self::resolved_place(hit, &packs))
    }

    /// "12 mi NE of Stanley": the nearest town (the pack's `reverse`), how far, and the compass point the point lies in from it.
    /// The same text, built the same way, as the `address` of a coordinates result in the map search.
    fn describe_point(&self, lat: f64, lon: f64) -> Option<String> {
        if !(lat.is_finite() && lon.is_finite()) {
            return None;
        }
        let t = self.geo.reverse(lat, lon)?;
        Some(format!("{} mi {} of {}", crate::geo::round_to(t.km / crate::geo::KM_PER_MI, 1), crate::geo::compass8((t.bearing + 180.0) % 360.0), t.label))
    }

    fn nearest_town(&self, lat: f64, lon: f64) -> Option<String> {
        if !(lat.is_finite() && lon.is_finite()) {
            return None;
        }
        self.geo.reverse(lat, lon).map(|t| t.name)
    }
}

impl PlaceSource for PackPlaceSource {
    fn geocoder(&self) -> Option<&dyn cache_tool::places::Geocoder> {
        Some(self)
    }

    fn categories(&self) -> Option<Vec<String>> {
        let cats = installed_categories(&self.packs.current());
        if cats.is_empty() {
            None
        } else {
            Some(cats.into_iter().map(|(id, _, _)| id).collect())
        }
    }

    fn geocode(&self, q: &GeocodeQuery) -> Result<GeocodeAnswer, ToolError> {
        if self.packs.current().is_empty() {
            return Err(ToolError::new(ToolError::NOT_SET_UP, "no places data is installed"));
        }
        let text = q.text.trim();
        let mut hits = match q.near.map(str::trim).filter(|n| !n.is_empty()) {
            Some(n) if !text.contains(',') => self.geo.forward(&format!("{text}, {n}"), q.bias, q.limit.max(1)),
            _ => Vec::new(),
        };
        if hits.is_empty() {
            hits = self.geo.forward(text, q.bias, q.limit.max(1));
        }
        let matches = hits
            .into_iter()
            .map(|h| {
                let mut m = PlaceMatch::new(h.name, h.lat, h.lon);
                m.kind = h.what;
                m.street = h.street;
                m.locality = h.locality;
                m.county = h.county;
                m.state = h.state;
                m.osm_category = h.osm_category;
                m.details = h.details;
                m.arrival = h.arrival;
                m.about = h.about;
                m.wikipedia = h.wikipedia;
                m.distance_km = q.bias.map(|(la, lo)| haversine_km(la, lo, h.lat, h.lon));
                m
            })
            .collect();
        Ok(GeocodeAnswer { matches, searched_within_km: None })
    }

    fn nearest(&self, q: &NearestQuery) -> Result<GeocodeAnswer, ToolError> {
        // The places tiles around the start first, when the host plugged in a feed (it fetches only online).
        self.feed.prepare(q.from.0, q.from.1, TOOL_PREPARE_WAIT);
        let packs = self.packs.current();
        let cats = installed_categories(&packs);
        if cats.is_empty() {
            return Err(ToolError::new(ToolError::NOT_SET_UP, "no places data is installed"));
        }
        let Some((id, title, _)) = cats.iter().find(|(id, _, _)| id == q.category) else {
            return Ok(GeocodeAnswer { matches: Vec::new(), searched_within_km: Some(MAX_KM) });
        };
        let ranked = ranked(&packs, id, q.from.0, q.from.1, q.limit.max(1)).map_err(|e| ToolError::new(ToolError::INTERNAL, e))?;
        let matches = ranked
            .iter()
            .map(|r| {
                let mut m = from_row(&packs, &r.row, title, Some(q.from));
                m.distance_km = Some(r.km);
                // The reference server's tiers: 1 = a hospital with an emergency department listing (confirmed), 3 = a hospital without one (likely).
                m.er_tier = match r.tier.as_deref() {
                    Some("confirmed") => Some(1),
                    Some("likely") => Some(3),
                    _ => None,
                };
                m
            })
            .collect();
        Ok(GeocodeAnswer { matches, searched_within_km: Some(MAX_KM) })
    }
}
