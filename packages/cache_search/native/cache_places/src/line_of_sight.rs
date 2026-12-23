//! Sample the installed elevation grid along a great-circle radio path.

use crate::geo::{bearing_deg, haversine_km, round_to, valid_elevation_m, GreatCircle};
use cache_tool::places::PointElevation;
use cache_tool::rf::{fresnel_radius_m, EFFECTIVE_EARTH_RADIUS_M};
use cache_tool::ToolError;
use serde_json::{json, Map, Value};

const SAMPLE_STEP_M: f64 = 10.0;
const MAX_PATH_M: f64 = 200_000.0;
const DEFAULT_HEIGHT_M: f64 = 2.0;
const FRESNEL_CLEARANCE: f64 = 0.6;

pub(super) struct Options {
    from_height_m: f64,
    to_height_m: f64,
    frequency_hz: Option<f64>,
}

impl Options {
    pub(super) fn from_args(args: &Map<String, Value>, has_from: bool) -> Result<Option<Self>, ToolError> {
        let requested = match args.get("line_of_sight") {
            None => None,
            Some(Value::Bool(value)) => Some(*value),
            Some(_) => return Err(ToolError::new(ToolError::BAD_ARGUMENTS, "line_of_sight must be a boolean")),
        };
        if requested == Some(true) && !has_from {
            return Err(ToolError::new(ToolError::BAD_ARGUMENTS, "line_of_sight requires from"));
        }
        let number = |key: &str| -> Result<Option<f64>, ToolError> {
            let Some(value) = args.get(key) else { return Ok(None) };
            if !has_from {
                return Err(ToolError::new(ToolError::BAD_ARGUMENTS, format!("{key} requires from")));
            }
            value.as_f64().filter(|x| x.is_finite() && *x >= 0.0).map(Some)
                .ok_or_else(|| ToolError::new(ToolError::BAD_ARGUMENTS, format!("{key} must be a non-negative number")))
        };
        let from_height_m = number("from_height_m")?;
        let to_height_m = number("to_height_m")?;
        let frequency_hz = number("frequency_mhz")?.map(|mhz| mhz * 1e6);
        if frequency_hz.is_some_and(|hz| hz <= 0.0 || !hz.is_finite()) {
            return Err(ToolError::new(ToolError::BAD_ARGUMENTS, "frequency_mhz must be positive and in range"));
        }
        let enabled = requested.unwrap_or(from_height_m.is_some() || to_height_m.is_some() || frequency_hz.is_some());
        Ok(enabled.then_some(Self {
            from_height_m: from_height_m.unwrap_or(DEFAULT_HEIGHT_M),
            to_height_m: to_height_m.unwrap_or(DEFAULT_HEIGHT_M),
            frequency_hz,
        }))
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

    fn json(&self, status_key: &str) -> Value {
        json!({
            status_key: if self.margin_m < 0.0 { "blocked" } else { "clear_at_sampled_points" },
            "worst_at_m": round_to(self.distance_m, 1),
            "shortfall_m": round_to((-self.margin_m).max(0.0), 2),
        })
    }

    fn describe(&self, subject: &str) -> String {
        if self.margin_m < 0.0 {
            format!("{subject} is blocked by {:.2} m at {:.1} m from the start.", -self.margin_m, self.distance_m)
        } else {
            format!("{subject} is clear at the sampled points.")
        }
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
    if length_m > MAX_PATH_M {
        return json!({
            "assessment_status": "path_too_long",
            "distance_m": round_to(length_m, 1),
            "detail": "Terrain sampling is limited to paths of 200 km or less.",
        });
    }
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
        result["assessment_status"] = json!("terrain_missing");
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
        let path = GreatCircle::new(from, bearing_deg(from.0, from.1, to.0, to.1));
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
    let mut summary = direct.describe("The direct path");
    let result_fields = result.as_object_mut().unwrap();
    result_fields.extend(direct.json("direct_path_status").as_object().unwrap().clone());
    if let Some(hz) = options.frequency_hz {
        result_fields.insert("frequency_mhz".into(), json!(hz / 1e6));
        result_fields.insert("fresnel_60".into(), fresnel.json("fresnel_clearance_status"));
        summary.push(' ');
        summary.push_str(&fresnel.describe("The 60% first Fresnel zone"));
    }
    result_fields.insert("summary".into(), json!(summary));
    result
}
