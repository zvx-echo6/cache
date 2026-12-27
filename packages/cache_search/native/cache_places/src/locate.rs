//! Facts about a named place or the phone's current position.

use crate::coord::{self, plus_code, usng};
use crate::geo::{bearing_deg, compass8, dms, haversine_km, km_to_mi, round_to, valid_elevation_m, GreatCircle};
use crate::geocoder::{is_partial, locate_hit};
use crate::line_of_sight;
use crate::{place_not_found, resolve_center, Geocoder, PackSet};
use cache_tool::places::PointElevationSlot;
use cache_tool::user::UserPointsSlot;
use cache_tool::{Tool, ToolCtx, ToolError, ToolOutput};
use serde_json::{json, Map, Value};
use std::sync::Arc;

pub(crate) fn mapped_elevation_source(kind: Option<&str>) -> &'static str {
    if crate::kind::is_peak(kind) {
        "map data (surveyed summit elevation)"
    } else {
        "map data (mapped elevation)"
    }
}

pub(crate) fn insert_elevation(out: &mut Map<String, Value>, metres: f64) {
    out.insert("elevation_ft".into(), json!((metres / 0.3048).round() as i64));
    out.insert("elevation_m".into(), json!(metres.round() as i64));
}

pub struct LocateTool {
    packs: Arc<PackSet>,
    geo: Arc<dyn Geocoder>,
    user: UserPointsSlot,
    elevation: PointElevationSlot,
}

#[derive(Default)]
struct LocatedPlace {
    lat: f64,
    lon: f64,
    name: String,
    address: String,
    kind: Option<(String, String)>,
    population: Option<i64>,
    ele_m: Option<f64>,
    about: Option<String>,
    wikipedia: Option<String>,
    coordinate: Option<coord::Parsed>,
    /// The query, when the place is only the closest match to it (its name merely starts with the query).
    partial_for: Option<String>,
}

struct Leg {
    bearing: f64,
    distance: f64,
}

impl Leg {
    fn from_args(args: &Map<String, Value>, has_from: bool) -> Result<Option<Self>, ToolError> {
        let bad = |detail| ToolError::new(ToolError::BAD_ARGUMENTS, detail);
        match (args.get("bearing_deg"), args.get("distance_m")) {
            (None, None) => Ok(None),
            (Some(bearing), Some(distance)) if !has_from => {
                let bearing = bearing.as_f64().filter(|x| (0.0..360.0).contains(x))
                    .ok_or_else(|| bad("bearing_deg must be from 0 to less than 360 degrees true"))?;
                let distance = distance.as_f64().filter(|x| (0.0..=std::f64::consts::PI * crate::geo::EARTH_KM * 1000.0).contains(x))
                    .ok_or_else(|| bad("distance_m must be between zero and half Earth's circumference"))?;
                Ok(Some(Self { bearing, distance }))
            }
            _ => Err(bad("dead reckoning requires both bearing_deg and distance_m, with place as the start or omitted for the phone")),
        }
    }
}

impl LocateTool {
    pub fn new(packs: Arc<PackSet>, geo: Arc<dyn Geocoder>) -> LocateTool {
        LocateTool { packs, geo, user: UserPointsSlot::default(), elevation: PointElevationSlot::default() }
    }

    /// The user's map layers: `place` matches a layer point by its exact name before the places search.
    pub fn with_user(mut self, user: UserPointsSlot) -> LocateTool {
        self.user = user;
        self
    }

    pub fn with_elevation(mut self, elevation: PointElevationSlot) -> LocateTool {
        self.elevation = elevation;
        self
    }

    fn named(&self, ctx: &ToolCtx, name: &str, bias: Option<(f64, f64)>) -> Result<LocatedPlace, ToolError> {
        if let Some(p) = ctx.places.resolve(name) {
            return Ok(LocatedPlace {
                lat: p.lat, lon: p.lon, name: p.name, address: format!("loc:{:.4},{:.4}", p.lat, p.lon), ..Default::default()
            });
        }
        if let Some(p) = cache_tool::user::current(&self.user).and_then(|u| u.named(name).into_iter().next()) {
            return Ok(LocatedPlace {
                lat: p.lat, lon: p.lon, name: p.name, address: p.address,
                kind: Some((p.kind, p.kind_label)), ..Default::default()
            });
        }
        if let Some(p) = coord::parse(name, bias).or_else(|| coord::parse_maidenhead(name)) {
            return Ok(LocatedPlace {
                lat: p.lat, lon: p.lon, name: name.trim().into(),
                address: format!("loc:{:.4},{:.4}", p.lat, p.lon), coordinate: Some(p),
                ..Default::default()
            });
        }
        if self.packs.current().is_empty() {
            return Err(ToolError::new(ToolError::NOT_SET_UP, "no places data is installed, so a place name cannot be looked up"));
        }
        let hit = locate_hit(&*self.geo, name, bias).ok_or_else(|| place_not_found(name))?;
        let partial_for = is_partial(&hit).then(|| name.trim().to_string());
        Ok(LocatedPlace {
            partial_for,
            lat: hit.lat, lon: hit.lon, name: hit.label, address: hit.address,
            kind: hit.kind_id.zip(hit.kind_label), population: hit.population, ele_m: hit.ele_m,
            about: hit.about, wikipedia: hit.wikipedia, coordinate: None,
        })
    }

    fn add_elevation(&self, out: &mut Map<String, Value>, place: &LocatedPlace) {
        let kind = place.kind.as_ref().map(|(id, _)| id.as_str());
        let sample = || {
            let reader = self.elevation.read().unwrap_or_else(|e| e.into_inner()).clone()?;
            let metres = reader.elevation_m(place.lat, place.lon).filter(|m| valid_elevation_m(*m))?;
            let source = if matches!(kind, Some("peak" | "volcano" | "saddle")) {
                "terrain data (about 15 m grid); a summit can read low"
            } else {
                "terrain data (about 15 m grid)"
            };
            Some((metres, source))
        };
        let mapped = place.ele_m.filter(|m| valid_elevation_m(*m)).map(|m| (m, mapped_elevation_source(kind)));
        if let Some((metres, source)) = mapped.or_else(sample) {
            insert_elevation(out, metres);
            out.insert("elevation_source".into(), json!(source));
        } else {
            out.insert("elevation_unavailable".into(), json!("terrain data for this area is not on this phone"));
        }
    }
}

impl Tool for LocateTool {
    fn name(&self) -> &'static str {
        "locate"
    }

    /// Always available: the phone's own position needs no data.
    fn schema(&self) -> Option<Value> {
        Some(json!({"type": "function", "function": {
            "name": "locate",
            "description": "Facts about one place, or about where the phone is now: coordinates, elevation, nearest town, and for a named place its straight-line distance and direction from the phone. Use for \"where am I\", \"what is my elevation\", \"how high is X\", \"where is X\" and \"how far is X\". Converts grids and estimates dead reckoning. It gives no routes or travel times. A place may include about (a short summary) and wikipedia (its article title); read its number to open the article.",
            "parameters": {"type": "object", "properties": {
                "place": {"type": "string", "minLength": 1, "maxLength": 300,
                          "description": "Place name or coordinates (lat/lon, UTM, MGRS, Maidenhead). Omit for the phone's current location."},
                "from": {"type": "string", "minLength": 1, "maxLength": 300,
                         "description": "Starting place for distance and direction. Omit for distance from the phone."},
                "line_of_sight": {"type": "boolean", "description": "With from, request radio terrain sampling. Report direct and Fresnel clearance separately."},
                "from_height_m": {"type": "number", "minimum": 0, "description": "Start antenna metres above ground (default 2)."},
                "to_height_m": {"type": "number", "minimum": 0, "description": "Destination antenna metres above ground (default 2)."},
                "frequency_mhz": {"type": "number", "minimum": 0, "description": "Positive MHz for 60% first Fresnel clearance."},
                "grid": {"type": "string", "enum": ["utm", "mgrs", "maidenhead"], "description": "Requested output grid."},
                "bearing_deg": {"type": "number", "minimum": 0, "exclusiveMaximum": 360, "description": "True bearing for dead reckoning from place or phone."},
                "distance_m": {"type": "number", "minimum": 0, "description": "Dead-reckoning distance in metres. Requires bearing_deg."}},
                "required": [], "additionalProperties": false}}}))
    }

    fn run(&self, ctx: &ToolCtx, args: &Value) -> Result<ToolOutput, ToolError> {
        let bad = |detail| ToolError::new(ToolError::BAD_ARGUMENTS, detail);
        let obj = args.as_object().ok_or_else(|| bad("arguments must be an object".into()))?;
        let get = |k: &str| -> Result<Option<&str>, ToolError> {
            match obj.get(k) {
                None => Ok(None),
                Some(Value::String(s)) if !s.trim().is_empty() => Ok(Some(s.as_str())),
                Some(_) => Err(bad(format!("{k:?} must be a non-empty string"))),
            }
        };
        // An old caller may still send `near`. It has no effect.
        let (place, from) = (get("place")?, get("from")?);
        if from.is_some() && place.is_none() {
            return Err(bad("place is required when from is given".into()));
        }
        let path_options = line_of_sight::Options::from_args(obj, from.is_some())?;
        let leg = Leg::from_args(obj, from.is_some())?;
        let grid = get("grid")?;
        if grid.is_some_and(|g| !matches!(g, "utm" | "mgrs" | "maidenhead")) {
            return Err(bad("grid must be utm, mgrs or maidenhead".into()));
        }

        let fix = ctx.location.map(|l| (l.lat, l.lon));
        let origin = from.map(|name| self.named(ctx, name, fix)).transpose()?;
        let bias = origin.as_ref().map(|p| (p.lat, p.lon)).or(fix);
        let start = if let Some(name) = place {
            self.named(ctx, name, bias)?
        } else {
            let c = resolve_center(ctx, &self.packs, &*self.geo, None)?;
            LocatedPlace {
                lat: c.lat, lon: c.lon, name: c.label, address: format!("loc:{:.4},{:.4}", c.lat, c.lon), ..Default::default()
            }
        };
        let found = if let Some(leg) = &leg {
            let (lat, lon) = GreatCircle::new((start.lat, start.lon), leg.bearing).point(leg.distance);
            LocatedPlace {
                lat, lon, name: format!("Estimated position from {}", start.name),
                address: format!("loc:{lat:.4},{lon:.4}"), ..Default::default()
            }
        } else {
            start
        };
        let (lat, lon) = (found.lat, found.lon);

        let mut out = Map::new();
        out.insert("address".into(), json!(found.address));
        out.insert("place_name".into(), json!(found.name));
        if let Some((id, label)) = &found.kind {
            out.insert("kind".into(), json!(id));
            out.insert("kind_label".into(), json!(label));
        }
        if let Some(query) = &found.partial_for {
            out.insert("match".into(), json!("partial"));
            out.insert("match_note".into(), json!(format!("closest match, not a place named '{query}'")));
        }
        if let Some(population) = found.population {
            out.insert("population".into(), json!(population));
        }
        out.insert("lat".into(), json!(round_to(lat, 5)));
        out.insert("lon".into(), json!(round_to(lon, 5)));
        out.insert("lat_lon_dms".into(), json!(dms(lat, lon)));
        if let Some(p) = &found.coordinate {
            out.insert("coordinate_input".into(), json!({"format": p.format, "precision_m": round_to(p.precision_m, 2)}));
        }
        if let Some(leg) = &leg {
            out.insert("dead_reckoning".into(), json!({
                "bearing_deg": leg.bearing, "distance_m": leg.distance,
                "method": "Estimated position on a spherical great circle using a true-north bearing."
            }));
        }
        self.add_elevation(&mut out, &found);
        if let Some(n) = self.geo.reverse(lat, lon) {
            out.insert("nearest_town".into(), json!(n.label));
            out.insert("distance_to_town_mi".into(), json!(round_to(km_to_mi(n.km), 1)));
        }
        if let Some((from_lat, from_lon)) = bias.filter(|_| place.is_some() && leg.is_none()) {
            let km = haversine_km(from_lat, from_lon, lat, lon);
            let bearing = bearing_deg(from_lat, from_lon, lat, lon);
            out.insert("distance_mi".into(), json!(round_to(km_to_mi(km), 1)));
            out.insert("distance_m".into(), json!(round_to(km * 1000.0, 1)));
            out.insert("direction".into(), json!(compass8(bearing)));
            out.insert("bearing_deg".into(), json!(round_to(bearing, 2).rem_euclid(360.0)));
            let note = origin.as_ref().map_or_else(
                || "straight-line from the phone's location".to_string(),
                |p| format!("straight-line from {}", p.name),
            );
            out.insert("distance_note".into(), json!(note));
        }
        if let (Some(origin), Some(path_options)) = (origin, path_options) {
            let terrain = self.elevation.read().unwrap_or_else(|e| e.into_inner()).clone();
            out.insert("line_of_sight".into(), line_of_sight::check(
                terrain.as_deref(), (origin.lat, origin.lon), (lat, lon), &path_options,
            ));
        }
        if let Some(l) = ctx.location.filter(|_| place.is_none() && leg.is_none()) {
            if let Some(a) = l.accuracy_m {
                out.insert("accuracy_m".into(), json!(a.round() as i64));
            }
            out.insert("fixed_at".into(), json!(l.fixed_at));
        }
        if let Some(u) = usng(lat, lon) {
            out.insert("usng".into(), json!(u));
        }
        if let Some(grid) = grid {
            let code = match grid {
                "utm" => coord::utm(lat, lon),
                "mgrs" => coord::usng(lat, lon).map(|code| code.replace(' ', "")),
                _ => coord::maidenhead(lat, lon),
            };
            if let Some(code) = code {
                out.insert(grid.into(), json!(code));
            } else {
                out.insert("grid_unavailable".into(), json!("UTM grids cover latitudes from 80° S to 84° N."));
            }
        }
        if let Some(p) = plus_code(lat, lon) {
            out.insert("plus_code".into(), json!(p));
        }
        if let Some(a) = found.about {
            out.insert("about".into(), json!(a));
        }
        if let Some(w) = found.wikipedia {
            out.insert("wikipedia".into(), json!(w));
        }
        Ok(ToolOutput::Json(Value::Object(out)))
    }
}
