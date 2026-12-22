//! cache_places: Cache's places data. The `places.sqlite` pack format (`schema`, read by `pack`), the offline geocoder
//! (`geocoder`), the coordinate formats (`coord`) and the two tools built on them: `nearby` and `locate`.
//!
//! The host registers both tools with `tools(&PlacesCfg)` when its config has a `places` section:
//! `{"packs": ["/path/places.sqlite", ...], "merged_dir": ".../regions/places"}`. Packs are opened on demand, so a pack downloaded later is picked up
//! without reopening the handle, and `nearby` leaves itself out of the tool schemas while no pack is installed.

pub mod about;
pub mod addr;
pub mod address;
pub mod coord;
pub mod embedpack;
pub mod feed;
pub mod fixture;
pub mod geo;
pub mod geocoder;
pub mod hours;
pub mod kind;
mod line_of_sight;
pub mod locate;
pub mod map;
pub mod merged;
pub mod nearby;
pub mod pack;
pub mod poi;
pub mod source;
pub mod schema;
pub mod share;
pub mod voice;

pub use feed::{FeedSlot, PlacesFeed, PrepareAnswer};
pub use geocoder::{GeoHit, Geocoder, HitKind, Nearest, PackGeocoder};
pub use locate::LocateTool;
pub use map::PlacesCore;
pub use nearby::NearbyTool;
pub use pack::{Pack, PackSet};
pub use source::PackPlaceSource;

use cache_tool::places::PointElevationSlot;
use cache_tool::user::UserPointsSlot;
use cache_tool::{Tool, ToolCtx, ToolError};
use chrono::DateTime;
use serde::Deserialize;
use std::sync::Arc;

/// The `places` section of the `cs_open` config.
#[derive(Debug, Clone, Deserialize)]
pub struct PlacesCfg {
    /// Single-region packs (format 1 or 2), searched after the merged database.
    pub packs: Vec<String>,
    /// The folder of the phone's merged database (`regions/places`, which holds `CURRENT`); None for none.
    #[serde(default)]
    pub merged_dir: Option<String>,
    /// Local z12 Terrarium PMTiles for desktop profiles.
    #[serde(default)]
    pub elevation_pmtiles: Option<String>,
}

/// `nearby` and `locate`, sharing one set of packs and one geocoder.
pub fn tools(cfg: &PlacesCfg) -> Vec<Box<dyn Tool>> {
    tools_and_source(cfg).0
}

/// The same tools plus the `PlaceSource` used by the place resolver, over the same packs.
pub fn tools_and_source(cfg: &PlacesCfg) -> (Vec<Box<dyn Tool>>, Arc<dyn cache_tool::places::PlaceSource>) {
    let (_, tools, source) = core_tools_and_source(cfg);
    (tools, source)
}

/// The places core, its tools and the place source the other tools read (see [`core_tools_and_source`]).
pub type CoreToolsAndSource = (Arc<PlacesCore>, Vec<Box<dyn Tool>>, Arc<dyn cache_tool::places::PlaceSource>);

/// `tools_and_source` plus the [`PlacesCore`] the map's search box (`cs_map_search`) runs on, over the same packs and geocoder.
pub fn core_tools_and_source(cfg: &PlacesCfg) -> CoreToolsAndSource {
    core_tools_and_source_with(cfg, UserPointsSlot::default())
}

/// `core_tools_and_source` with the user's own points (imported repeaters, map layers) plugged into `nearby` and `locate`.
pub fn core_tools_and_source_with(cfg: &PlacesCfg, user: UserPointsSlot) -> CoreToolsAndSource {
    core_tools_and_source_with_elevation(cfg, user, PointElevationSlot::default())
}

/// Supply the elevation slot configured by the host.
pub fn core_tools_and_source_with_elevation(cfg: &PlacesCfg, user: UserPointsSlot, elevation: PointElevationSlot) -> CoreToolsAndSource {
    let core = Arc::new(PlacesCore::new(cfg));
    let (packs, geo, feed) = (core.packs.clone(), core.geo.clone(), core.feed.clone());
    let tools: Vec<Box<dyn Tool>> = vec![
        Box::new(NearbyTool::new(packs.clone(), geo.clone()).with_feed(feed.clone()).with_user(user.clone())),
        Box::new(LocateTool::new(packs.clone(), geo.clone()).with_user(user).with_elevation(elevation)),
    ];
    (core, tools, Arc::new(PackPlaceSource::new(packs, geo).with_feed(feed)))
}

/// "12 days old" for a pack built at `built_at`, as of `now` (both ISO 8601 with offset); None when either is unreadable.
pub fn age_words(now: &str, built_at: &str) -> Option<String> {
    let secs = (DateTime::parse_from_rfc3339(now.trim()).ok()?.timestamp() - DateTime::parse_from_rfc3339(built_at.trim()).ok()?.timestamp()).max(0);
    let plural = |n: i64, unit: &str| format!("{n} {unit}{} old", if n == 1 { "" } else { "s" });
    Some(if secs < 60 {
        "less than a minute old".into()
    } else if secs < 3600 {
        plural(secs / 60, "minute")
    } else if secs < 86400 {
        plural(secs / 3600, "hour")
    } else {
        plural(secs / 86400, "day")
    })
}

/// Where a tool's question is centred: a saved place, a place the geocoder finds, or the phone's location.
pub(crate) struct Center {
    pub lat: f64,
    pub lon: f64,
    /// "current location", the saved place's name, or the geocoder's label.
    pub label: String,
    pub origin_town: Option<String>,
}

pub(crate) fn resolve_center(ctx: &ToolCtx, packs: &PackSet, geo: &dyn Geocoder, near: Option<&str>) -> Result<Center, ToolError> {
    match near {
        Some(name) => {
            if let Some(p) = ctx.places.resolve(name) {
                return Ok(Center { lat: p.lat, lon: p.lon, label: p.name, origin_town: None });
            }
            if packs.current().is_empty() {
                return Err(ToolError::new(ToolError::NOT_SET_UP, "no places data is installed, so a place name cannot be looked up"));
            }
            let bias = ctx.location.map(|l| (l.lat, l.lon));
            // Only a hit the geocoder itself rates as the place the query named; an any-word match is not one.
            match geocoder::named_hit(geo, name, bias) {
                Some(h) => Ok(Center {
                    lat: h.lat, lon: h.lon, label: h.label,
                    origin_town: h.address.strip_prefix("town:").map(str::to_owned),
                }),
                None => match ctx.location {
                    Some(l) => Ok(Center {
                        lat: l.lat,
                        lon: l.lon,
                        label: format!("current location (nothing found named \"{}\")", name.trim()),
                        origin_town: None,
                    }),
                    None => Err(ToolError::new("geocode_empty", format!("no place matches {:?}", name.trim())).with("query", name.trim())),
                },
            }
        }
        None => match ctx.location {
            Some(l) => Ok(Center { lat: l.lat, lon: l.lon, label: "current location".into(), origin_town: None }),
            None => Err(ToolError::new(ToolError::NO_LOCATION, "no place was given and the phone's location is not known")),
        },
    }
}
