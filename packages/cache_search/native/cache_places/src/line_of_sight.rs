//! Sample the installed elevation grid along a great-circle radio path.

use crate::geo::{bearing_deg, haversine_km, round_to, valid_elevation_m, EARTH_KM};
use cache_tool::places::PointElevation;
use cache_tool::rf::{fresnel_radius_m, EFFECTIVE_EARTH_RADIUS_M};
use cache_tool::ToolError;
use serde_json::{json, Map, Value};

const SAMPLE_STEP_M: f64 = 10.0;
const DEFAULT_HEIGHT_M: f64 = 2.0;
const FRESNEL_CLEARANCE: f64 = 0.6;

pub(super) struct Options {
    from_height_m: f64,
    to_height_m: f64,
    frequency_hz: Option<f64>,
}

impl Options {
    pub(super) fn from_args(args: &Map<String, Value>, has_from: bool) -> Result<Self, ToolError> {
        let number = |key: &str| -> Result<Option<f64>, ToolError> {
            let Some(value) = args.get(key) else { return Ok(None) };
            if !has_from {
                return Err(ToolError::new(ToolError::BAD_ARGUMENTS, format!("{key} requires from")));
            }
            value.as_f64().filter(|x| x.is_finite() && *x >= 0.0).map(Some)
                .ok_or_else(|| ToolError::new(ToolError::BAD_ARGUMENTS, format!("{key} must be a non-negative number")))
        };
        let from_height_m = number("from_height_m")?.unwrap_or(DEFAULT_HEIGHT_M);
        let to_height_m = number("to_height_m")?.unwrap_or(DEFAULT_HEIGHT_M);
        let frequency_hz = number("frequency_mhz")?.map(|mhz| mhz * 1e6);
        if frequency_hz.is_some_and(|hz| hz <= 0.0 || !hz.is_finite()) {
            return Err(ToolError::new(ToolError::BAD_ARGUMENTS, "frequency_mhz must be positive and in range"));
        }
        Ok(Self { from_height_m, to_height_m, frequency_hz })
    }
}

struct Clearance {
    distance_m: f64,
    margin_m: f64,
}

impl Clearance {
    fn update(&mut self, distance_m: f64, margin_m: f64) {
        if margin_m < self.margin_m {
            *self = Self { distance_m, margin_m };
        }
    }

    fn json(&self) -> Value {
        json!({
            "status": if self.margin_m < 0.0 { "blocked" } else { "clear" },
            "worst_at_m": round_to(self.distance_m, 1),
            "shortfall_m": round_to((-self.margin_m).max(0.0), 2),
        })
    }
}

/// Cache the starting point and bearing in radians for the forward great-circle calculation.
struct Path {
    lat_sin: f64,
    lat_cos: f64,
    lon: f64,
    bearing: f64,
}

impl Path {
    fn new(from: (f64, f64), to: (f64, f64)) -> Self {
        let (lat_sin, lat_cos) = from.0.to_radians().sin_cos();
        Self { lat_sin, lat_cos, lon: from.1, bearing: bearing_deg(from.0, from.1, to.0, to.1).to_radians() }
    }

    fn point(&self, distance_m: f64) -> (f64, f64) {
        let (s, c) = (distance_m / (EARTH_KM * 1000.0)).sin_cos();
        let lat = (self.lat_sin * c + self.lat_cos * s * self.bearing.cos()).clamp(-1.0, 1.0).asin();
        let dlon = (self.bearing.sin() * s * self.lat_cos).atan2(c - self.lat_sin * lat.sin());
        (lat.to_degrees(), (self.lon + dlon.to_degrees() + 180.0).rem_euclid(360.0) - 180.0)
    }
}

pub(super) fn check(
    terrain: Option<&dyn PointElevation>,
    from: (f64, f64),
    to: (f64, f64),
    options: &Options,
) -> Value {
    let sample = |(lat, lon)| terrain?.elevation_m(lat, lon).filter(|m| valid_elevation_m(*m));
    let length_m = haversine_km(from.0, from.1, to.0, to.1) * 1000.0;
    let start = sample(from);
    let end = sample(to);
    let mut result = json!({
        "distance_m": round_to(length_m, 1),
        "from_elevation_m": start.map(|m| round_to(m, 1)),
        "to_elevation_m": end.map(|m| round_to(m, 1)),
        "from_height_m": options.from_height_m,
        "to_height_m": options.to_height_m,
    });
    let missing = |mut result: Value, at_m: f64| {
        result["status"] = json!("terrain_missing");
        result["missing_at_m"] = json!(round_to(at_m, 1));
        result["detail"] = json!("Terrain data is not available for the whole path on this device.");
        result
    };
    let Some(start) = start else { return missing(result, 0.0) };
    let Some(end) = end else { return missing(result, length_m) };
    let mut direct = Clearance { distance_m: 0.0, margin_m: options.from_height_m.min(options.to_height_m) };
    let mut fresnel = Clearance { distance_m: 0.0, margin_m: direct.margin_m };
    if length_m > 0.0 {
        direct.margin_m = f64::INFINITY;
        fresnel.margin_m = f64::INFINITY;
        let path = Path::new(from, to);
        let steps = (length_m / SAMPLE_STEP_M).ceil().max(2.0) as usize;
        for step in 1..steps {
            let fraction = step as f64 / steps as f64;
            let d1 = length_m * fraction;
            let d2 = length_m - d1;
            let Some(ground) = sample(path.point(d1)) else { return missing(result, d1) };
            let bulge = d1 * d2 / (2.0 * EFFECTIVE_EARTH_RADIUS_M);
            let ray = (start + options.from_height_m) * (1.0 - fraction) + (end + options.to_height_m) * fraction;
            let margin = ray - ground - bulge;
            direct.update(d1, margin);
            if let Some(hz) = options.frequency_hz {
                fresnel.update(d1, margin - FRESNEL_CLEARANCE * fresnel_radius_m(d1, d2, hz));
            }
        }
    }
    let result_fields = result.as_object_mut().unwrap();
    result_fields.extend(direct.json().as_object().unwrap().clone());
    if let Some(hz) = options.frequency_hz {
        result_fields.insert("frequency_mhz".into(), json!(hz / 1e6));
        result_fields.insert("fresnel_60".into(), fresnel.json());
    }
    result
}
