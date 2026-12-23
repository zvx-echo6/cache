//! Structured GPS track exchange. The ordinary layer reader still flattens
//! legacy layers into features. Notebook import uses this reader instead.

use super::{bad, esc, layer_name, point, waypoints_and_routes, El, ParsedLayer};
use crate::mapdata::{xml::parse_limited, MAX_FILE_BYTES};
use chrono::{DateTime, Datelike, SecondsFormat, Utc};
use std::fmt::Write;

const GPX_NS: &str = "http://www.topografix.com/GPX/1/1";
const CACHE_NS: &str = "https://cached.info/ns/gpx/1";
const MAX_TRACKS: usize = 10_000;
pub const TRACK_POINT_LIMIT: usize = 500_000;

#[derive(Debug, Clone, PartialEq, Default)]
pub struct GpxTrack {
    pub name: String,
    pub segments: Vec<GpxTrackSegment>,
    pub started_ms: Option<i64>,
    pub ended_ms: Option<i64>,
    pub active_ms: Option<i64>,
    pub distance_partial: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct GpxTrackSegment {
    pub reason: String,
    pub points: Vec<GpxTrackPoint>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GpxTrackPoint {
    pub lat: f64,
    pub lon: f64,
    pub time_ms: Option<i64>,
    pub elevation: Option<f64>,
    pub elapsed_ms: Option<i64>,
    pub height_source: Option<HeightSource>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum HeightSource {
    Device,
    Terrain,
    Gpx,
}

impl HeightSource {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Device => "device",
            Self::Terrain => "terrain",
            Self::Gpx => "gpx",
        }
    }

    pub fn parse(source: &str) -> Option<Self> {
        match source {
            "device" => Some(Self::Device),
            "terrain" => Some(Self::Terrain),
            "gpx" => Some(Self::Gpx),
            _ => None,
        }
    }
}

#[derive(Debug)]
pub struct GpxTrackFile {
    pub layer: ParsedLayer,
    pub tracks: Vec<GpxTrack>,
    pub empty_tracks: usize,
}

fn timestamp(value: &str) -> Option<i64> {
    let date = DateTime::parse_from_rfc3339(value.trim()).ok()?;
    utc_time(date.timestamp_millis()).map(|_| date.timestamp_millis())
}

pub fn utc_time(ms: i64) -> Option<String> {
    let date = DateTime::<Utc>::from_timestamp_millis(ms)?;
    (1..=9999).contains(&date.year()).then(|| date.to_rfc3339_opts(SecondsFormat::Millis, true))
}

fn kids<'a>(e: &'a El, name: &'a str) -> impl Iterator<Item = &'a El> + 'a {
    e.kids(name).filter(move |k| k.namespace == e.namespace)
}

fn child_text(e: &El, name: &str) -> Option<String> {
    kids(e, name).next().map(|k| k.text.trim().to_string()).filter(|s| !s.is_empty())
}

fn extension<'a>(e: &'a El, name: &'a str) -> Option<&'a El> {
    kids(e, "extensions").next()?.kids(name).find(|x| x.namespace.as_deref() == Some(CACHE_NS) && x.attr("v") == Some("1"))
}

pub fn parse_tracks(bytes: &[u8]) -> crate::Result<GpxTrackFile> {
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(bad("GPX: file exceeds 64 MiB"));
    }
    let text = std::str::from_utf8(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes))
        .map_err(|_| bad("GPX: not UTF-8 text"))?;
    let root = parse_limited(text, "GPX", 2_100_000)?;
    if root.name != "gpx" ||
        !matches!(root.namespace.as_deref(), None | Some(GPX_NS | "http://www.topografix.com/GPX/1/0"))
    {
        return Err(bad("GPX: the file is not GPX"));
    }
    let mut track_points = 0;
    let mut empty_tracks = 0;
    let mut tracks = Vec::new();
    for e in kids(&root, "trk") {
        if tracks.len() + empty_tracks == MAX_TRACKS {
            return Err(bad("GPX: too many tracks"));
        }
        let mut track = GpxTrack {
            name: child_text(e, "name").map(|n| crate::mapdata::collapse(&n)).unwrap_or_default(),
            ..GpxTrack::default()
        };
        if let Some(session) = extension(e, "session") {
            track.started_ms = session.attr("start").and_then(timestamp);
            track.ended_ms = session.attr("end").and_then(timestamp);
            track.active_ms = session.attr("activeMs").and_then(|v| v.parse::<i64>().ok()).filter(|&n| n >= 0);
            track.distance_partial = session.attr("partial") == Some("true");
        }
        for seg in kids(e, "trkseg") {
            let reason = extension(seg, "break").and_then(|x| x.attr("reason"))
                .filter(|v| matches!(*v, "start" | "resume" | "gap" | "import")).unwrap_or("import");
            let mut points = Vec::new();
            for p in kids(seg, "trkpt") {
                track_points += 1;
                if track_points > TRACK_POINT_LIMIT {
                    return Err(bad("GPX: too many track points"));
                }
                let (lat, lon) = point(p)?;
                let time_ms = child_text(p, "time").as_deref().and_then(timestamp);
                let elevation = child_text(p, "ele").and_then(|v| v.parse::<f64>().ok())
                    .filter(|v| (-20_000.0..=100_000.0).contains(v));
                let sample = extension(p, "sample");
                let elapsed_ms = sample.and_then(|x| x.attr("elapsedMs")).and_then(|v| v.parse::<i64>().ok())
                    .filter(|&n| (0..=86_400_000 * 366).contains(&n));
                let height_source = elevation.map(|_| sample.and_then(|x| x.attr("heightSource"))
                    .and_then(HeightSource::parse).unwrap_or(HeightSource::Gpx));
                points.push(GpxTrackPoint { lat, lon, time_ms, elevation, elapsed_ms, height_source });
            }
            if !points.is_empty() {
                track.segments.push(GpxTrackSegment { reason: reason.into(), points });
            }
        }
        if track.segments.is_empty() {
            empty_tracks += 1;
        } else {
            tracks.push(track);
        }
    }
    let features = waypoints_and_routes(&root, true)?;
    Ok(GpxTrackFile { layer: ParsedLayer { name: layer_name(&root), features, private: None }, tracks, empty_tracks })
}

fn xml_text(s: &str) -> String {
    esc(&s.chars().filter(|c| matches!(c, '\u{9}' | '\u{a}' | '\u{d}' | '\u{20}'..='\u{d7ff}' |
        '\u{e000}'..='\u{fffd}' | '\u{10000}'..='\u{10ffff}')).collect::<String>())
}

impl GpxTrack {
    pub fn has_path(&self) -> bool {
        self.segments.iter().any(|s| s.points.windows(2).any(|w| (w[0].lat, w[0].lon) != (w[1].lat, w[1].lon)))
    }

    pub fn all_points_timed(&self) -> bool {
        self.segments.iter().flat_map(|s| &s.points).all(|p| p.time_ms.and_then(utc_time).is_some())
    }
}

/// Canonical coordinates use eight decimal places, elevation uses three,
/// and time is expressed as UTC milliseconds. Cache metadata is optional.
pub fn write_track(track: &GpxTrack, extensions: bool) -> crate::Result<String> {
    if !track.has_path() {
        return Err(bad("No path recorded"));
    }
    if track.segments.iter().map(|s| s.points.len()).sum::<usize>() > TRACK_POINT_LIMIT {
        return Err(bad("GPX: too many track points"));
    }
    let mut text = String::from("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    write!(text, "<gpx version=\"1.1\" creator=\"Cache\" xmlns=\"{GPX_NS}\"").unwrap();
    if extensions {
        write!(text, " xmlns:cache=\"{CACHE_NS}\"").unwrap();
    }
    writeln!(text, ">\n<trk>\n<name>{}</name>", xml_text(&track.name)).unwrap();
    if extensions && (track.active_ms.is_some() || track.started_ms.is_some() || track.distance_partial) {
        write!(text, "<extensions><cache:session v=\"1\"").unwrap();
        if let Some(start) = track.started_ms.and_then(utc_time) {
            write!(text, " start=\"{start}\"").unwrap();
        }
        if let Some(end) = track.ended_ms.and_then(utc_time) {
            write!(text, " end=\"{end}\"").unwrap();
        }
        if let Some(active) = track.active_ms.filter(|&v| v >= 0) {
            write!(text, " activeMs=\"{active}\"").unwrap();
        }
        if track.distance_partial {
            text.push_str(" partial=\"true\"");
        }
        text.push_str("/></extensions>\n");
    }
    for segment in track.segments.iter().filter(|s| !s.points.is_empty()) {
        text.push_str("<trkseg>\n");
        for p in &segment.points {
            if !super::super::coord_ok(p.lat, p.lon) {
                return Err(bad("GPX: a track point has invalid coordinates"));
            }
            let lon = if p.lon >= 179.999_999_995 { -180.0 } else { p.lon };
            write!(text, "<trkpt lat=\"{:.8}\" lon=\"{lon:.8}\">", p.lat).unwrap();
            if let Some(elevation) = p.elevation.filter(|v| (-20_000.0..=100_000.0).contains(v)) {
                write!(text, "<ele>{elevation:.3}</ele>").unwrap();
            }
            if let Some(time) = p.time_ms.and_then(utc_time) {
                write!(text, "<time>{time}</time>").unwrap();
            }
            if extensions && (p.elapsed_ms.is_some() || p.height_source.is_some()) {
                write!(text, "<extensions><cache:sample v=\"1\"").unwrap();
                if let Some(elapsed) = p.elapsed_ms.filter(|&v| v >= 0) {
                    write!(text, " elapsedMs=\"{elapsed}\"").unwrap();
                }
                if let Some(source) = p.height_source.filter(|_| p.elevation.is_some()) {
                    write!(text, " heightSource=\"{}\"", source.as_str()).unwrap();
                }
                text.push_str("/></extensions>");
            }
            text.push_str("</trkpt>\n");
        }
        if extensions && matches!(segment.reason.as_str(), "resume" | "gap" | "start") {
            writeln!(text, "<extensions><cache:break v=\"1\" reason=\"{}\"/></extensions>", segment.reason).unwrap();
        }
        text.push_str("</trkseg>\n");
    }
    text.push_str("</trk>\n</gpx>\n");
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    const MIXED: &[u8] = include_bytes!("fixtures/mixed-tracks.gpx");

    #[test]
    fn parses_tracks_separately_with_offsets_segments_and_missing_fields() {
        let parsed = parse_tracks(MIXED).unwrap();
        assert_eq!(parsed.layer.features.len(), 2);
        assert_eq!(parsed.tracks.len(), 2);
        assert_eq!(parsed.empty_tracks, 1);
        let first = &parsed.tracks[0];
        assert_eq!(first.name, "Crête & canyon <walk>");
        assert_eq!(first.active_ms, None, "foreign session element is ignored");
        assert_eq!(first.segments[1].reason, "resume");
        assert_eq!(first.segments[2].points.len(), 1);
        assert_eq!(first.segments[0].points[0].time_ms.and_then(utc_time).as_deref(), Some("2026-12-21T17:00:00.125Z"));
        assert_eq!(first.segments[0].points[0].elevation, Some(0.0));
        assert_eq!(first.segments[0].points[1].elevation, Some(-4.25));
        assert!(first.all_points_timed());
        let untimed = &parsed.tracks[1];
        assert!(!untimed.all_points_timed());
        assert_eq!(untimed.segments[0].points[0].time_ms, None);
        assert_eq!(untimed.segments[0].points[0].elevation, None);
    }

    /// Verify the GPX 1.1 subset used here with an independent XML traversal,
    /// including the additional point timestamps required by Strava uploads.
    fn assert_activity_shape(xml: &str, extensions: bool) {
        let root = parse_limited(xml, "fixture", 1024).unwrap();
        assert_eq!(root.namespace.as_deref(), Some(GPX_NS));
        assert_eq!(root.attr("version"), Some("1.1"));
        assert_eq!(root.attr("creator"), Some("Cache"));
        assert_eq!(root.children.len(), 1);
        let track = &root.children[0];
        assert_eq!(track.name, "trk");
        assert_eq!(track.children[0].name, "name");
        let prefix = if extensions { 2 } else { 1 };
        assert_eq!(track.children.len(), 3 + prefix);
        if extensions {
            let meta = &track.children[1];
            assert_eq!(meta.name, "extensions");
            assert_eq!(meta.children[0].namespace.as_deref(), Some(CACHE_NS));
            assert_eq!(meta.children[0].attr("v"), Some("1"));
        }
        for (segment, length) in track.children[prefix..].iter().zip([2, 2, 1]) {
            assert_eq!(segment.name, "trkseg");
            assert_eq!(segment.namespace.as_deref(), Some(GPX_NS));
            let mut points = 0;
            for node in &segment.children {
                if node.name == "extensions" {
                    assert!(extensions);
                    assert_eq!(points, length, "GPX segment extensions follow the points");
                    assert!(node.children.iter().all(|n| n.namespace.as_deref() == Some(CACHE_NS)));
                    continue;
                }
                assert_eq!(node.name, "trkpt");
                assert_eq!(node.namespace.as_deref(), Some(GPX_NS));
                let lat: f64 = node.attr("lat").unwrap().parse().unwrap();
                let lon: f64 = node.attr("lon").unwrap().parse().unwrap();
                assert!((-90.0..=90.0).contains(&lat) && (-180.0..180.0).contains(&lon));
                let tags: Vec<_> = node.children.iter().map(|child| child.name.as_str()).collect();
                assert!(matches!(tags.as_slice(),
                    ["time"] | ["ele", "time"] | ["time", "extensions"] | ["ele", "time", "extensions"]));
                let time = &node.child("time").expect("Strava needs a timestamp per track point").text;
                assert_eq!(time, &utc_time(timestamp(time).unwrap()).unwrap());
                points += 1;
            }
            assert_eq!(points, length);
        }
    }

    #[test]
    fn exports_gpx_11_activity_with_and_without_extensions() {
        let mut track = parse_tracks(MIXED).unwrap().tracks.remove(0);
        track.started_ms = timestamp("2026-12-21T17:00:00Z");
        track.ended_ms = timestamp("2026-12-21T17:15:02Z");
        track.active_ms = Some(120_000);
        for extensions in [false, true] {
            let xml = write_track(&track, extensions).unwrap();
            assert_activity_shape(&xml, extensions);
            assert!(xml.contains("Crête &amp; canyon &lt;walk&gt;"));
            for excluded in ["Trailhead", "Approach", "steps", "calibration", "foreign:"] {
                assert!(!xml.contains(excluded));
            }
            let parsed = parse_tracks(xml.as_bytes()).unwrap().tracks.remove(0);
            assert_eq!(parsed.name, track.name);
            assert_eq!(parsed.active_ms, extensions.then_some(120_000));
            for (actual, expected) in parsed.segments.iter().zip(&track.segments) {
                assert_eq!(actual.points, expected.points);
                assert_eq!(actual.reason, if extensions { &expected.reason } else { "import" });
            }
            if let Some(dir) = std::env::var_os("CACHE_GPX_FIXTURE_DIR") {
                let target = std::path::Path::new(&dir).join(if extensions { "cache-activity.gpx" } else { "plain-activity.gpx" });
                std::fs::write(target, xml).unwrap();
            }
        }
        let untimed = &parse_tracks(MIXED).unwrap().tracks[1];
        assert!(!write_track(untimed, true).unwrap().contains("<time>"));
    }

    #[test]
    fn bounds_input_and_rejects_invalid_geometry() {
        let malformed = br#"<gpx><trk><trkseg><trkpt lat="95" lon="0"/></trkseg></trk></gpx>"#;
        assert!(parse_tracks(malformed).is_err());
        assert!(parse_tracks(b"<gpx/><gpx/>").is_err());
        assert!(parse_tracks(b"<!DOCTYPE gpx><gpx/>").is_err());
        let nested = format!("<gpx>{}{}</gpx>", "<a>".repeat(205), "</a>".repeat(205));
        assert!(parse_tracks(nested.as_bytes()).is_err());
        let oversized = vec![b' '; MAX_FILE_BYTES as usize + 1];
        assert!(parse_tracks(&oversized).unwrap_err().message.contains("64 MiB"));
    }
}
