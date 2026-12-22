//! Conversion between canonical track rows and portable GPX. The import
//! transaction never creates a live session or a generic notebook layer.

use super::*;
use cache_user::mapdata::gpx::{self, GpxTrack, GpxTrackPoint, GpxTrackSegment, HeightSource, TRACK_POINT_LIMIT};

pub(super) struct Bounds(Option<[f64; 4]>);

impl Bounds {
    pub(super) fn from_json(value: &Value) -> Self {
        let parse = || Some([value["south"].as_f64()?, value["west"].as_f64()?, value["north"].as_f64()?, value["east"].as_f64()?]);
        Self(parse())
    }

    pub(super) fn add(&mut self, lat: f64, lon: f64) {
        let Some([south, west, north, east]) = self.0 else {
            self.0 = Some([lat, lon, lat, lon]);
            return;
        };
        let mut west = west;
        let mut east = east;
        let unwrapped = west + (lon - west).rem_euclid(360.0);
        if unwrapped > east {
            let left = unwrapped - 360.0;
            if west - left < unwrapped - east {
                west = left;
            } else {
                east = unwrapped;
            }
        }
        if west < -180.0 {
            west += 360.0;
            east += 360.0;
        }
        self.0 = Some([south.min(lat), west, north.max(lat), east]);
    }

    pub(super) fn json(self) -> Option<String> {
        self.0.map(|[south, west, north, east]| json!({"south":south, "west":west, "north":north, "east":east}).to_string())
    }
}

pub(super) fn bounds(c: &Connection, id: &str) -> Result<Option<String>> {
    let mut st = c.prepare("SELECT lat,lon FROM track_points WHERE track_id=?1 ORDER BY lon")?;
    let mut south: f64 = 90.0;
    let mut north: f64 = -90.0;
    let mut first: Option<f64> = None;
    let mut previous = 0.0;
    let mut largest = (0.0, 0.0, -1.0);
    let mut rows = st.query([id])?;
    while let Some(row) = rows.next()? {
        let lat = row.get::<_, f64>(0)?;
        let lon = row.get::<_, f64>(1)?;
        south = south.min(lat);
        north = north.max(lat);
        if first.is_some() && lon - previous > largest.2 {
            largest = (lon, previous + 360.0, lon - previous);
        }
        first.get_or_insert(lon);
        previous = lon;
    }
    Ok(first.map(|first| {
        let (west, east) = if first + 360.0 - previous >= largest.2 { (first, previous) } else { (largest.0, largest.1) };
        json!({"south": south, "west": west, "north": north, "east": east}).to_string()
    }))
}

pub(crate) fn import(c: &mut Connection, tracks: Vec<GpxTrack>, when: &str) -> Result<Value> {
    let fallback = parse_when(when)?.1 * 1_000;
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut ids = Vec::with_capacity(tracks.len());
    let mut book = None;
    let mut points = 0;
    for track in tracks {
        points += track.segments.iter().map(|s| s.points.len()).sum::<usize>();
        if points > TRACK_POINT_LIMIT {
            return Err(Error::bad("GPX: too many track points"));
        }
        if track.segments.iter().all(|s| s.points.is_empty()) {
            continue;
        }
        let entry = save_one(&tx, track, when, fallback)?;
        ids.push(entry["id"].clone());
        book = entry["notebook_id"].as_str().map(str::to_owned);
    }
    tx.commit()?;
    Ok(json!({"track_ids":ids, "tracks_notebook_id":book}))
}

fn save_one(c: &Connection, track: GpxTrack, when: &str, fallback: i64) -> Result<Value> {
    let mut first_time = None;
    let mut latest_time = None;
    let mut last_timed = None;
    let mut segment_duration: i64 = 0;
    let mut disorder = false;
    let mut timed = 0;
    let mut count = 0;
    let mut distance = 0.0;
    let mut lines = 0;
    let mut partial = track.distance_partial;
    let mut elevation = Elevation::default();
    let id = new_id();
    c.execute(
        "INSERT INTO tracks(id,state,started_local,checkpoint_ms,sampling)
         VALUES(?1,'finished',?2,?3,'balanced')",
        params![id, when, fallback],
    )?;
    for (segment, span) in track.segments.iter().filter(|s| !s.points.is_empty()).enumerate() {
        if !matches!(span.reason.as_str(), "start" | "gap" | "resume" | "import") {
            return Err(Error::bad("unknown GPX segment reason"));
        }
        partial |= span.reason == "gap";
        c.execute("INSERT INTO track_segments VALUES(?1,?2,0,?3)", params![id, segment, span.reason])?;
        let mut previous: Option<Point> = None;
        let mut along = 0.0;
        for p in &span.points {
            let point = Point {
                lat: p.lat, lon: p.lon, time_ms: p.time_ms, elapsed_ms: p.elapsed_ms,
                accuracy: None, device_altitude: None, vertical_accuracy: None, elevation: p.elevation,
                height_source: p.elevation.map(|_| p.height_source.unwrap_or(HeightSource::Gpx).as_str().into()),
                height_reference: p.elevation.map(|_| "msl".into()),
            };
            if !point.valid() {
                return Err(Error::bad("invalid GPX track point"));
            }
            if let Some(ms) = point.time_ms {
                if gpx::utc_time(ms).is_none() {
                    return Err(Error::bad("invalid GPX track point time"));
                }
                disorder |= last_timed.is_some_and(|prev| prev > ms);
                last_timed = Some(ms);
                first_time = Some(first_time.map_or(ms, |old: i64| old.min(ms)));
                latest_time = Some(latest_time.map_or(ms, |old: i64| old.max(ms)));
                timed += 1;
            }
            if let Some(old) = &previous {
                if let (Some(a), Some(b)) = (old.time_ms, point.time_ms) {
                    if b > a {
                        segment_duration = segment_duration.saturating_add(b - a);
                    }
                }
                along += point.distance(old.lat, old.lon);
            }
            elevation.point(along, point.elevation, p.height_source.unwrap_or(HeightSource::Gpx));
            insert_point(c, &id, count, segment as i64, &point)?;
            count += 1;
            previous = Some(point);
        }
        elevation.segment_end(span.points.len() > 1);
        distance += along;
        lines += i64::from(along > 0.0);
    }
    let complete = timed == count && timed > 0 && !disorder;
    let timing = if timed == 0 {
        "unknown"
    } else if !complete {
        "incomplete"
    } else {
        "estimated"
    };
    let start = track.started_ms.filter(|v| first_time.is_none_or(|t| *v <= t));
    let end = track.ended_ms.filter(|v| latest_time.is_none_or(|t| *v >= t));
    let exact = match (start, end, track.active_ms) {
        (Some(start), Some(end), Some(active)) if end >= start && (0..=end - start).contains(&active) && complete => Some(active),
        _ => None,
    };
    let active = exact.unwrap_or(segment_duration);
    let occurred = first_time.and_then(|ts| gpx::utc_time(start.unwrap_or(ts))).unwrap_or_else(|| when.to_owned());
    let ended = latest_time.map(|ts| end.unwrap_or(ts));
    let checkpoint = ended.unwrap_or(fallback);
    let bounds = bounds(c, &id)?;
    c.execute(
        "UPDATE tracks SET started_local=?2,ended_ms=?3,checkpoint_ms=?4,active_ms=?5,count=?6,metres=?7,
         partial=?8,ascent=?9,descent=?10,height_partial=?11,timed=?12,lines=?13,timing=?14,bounds_json=?15 WHERE id=?1",
        params![id, occurred, ended, checkpoint, active, count, distance, partial,
            elevation.measured.then_some(elevation.up), elevation.measured.then_some(elevation.down), elevation.partial,
            timed, lines, if exact.is_some() { "exact" } else { timing }, bounds],
    )?;
    attach(c, &id, &occurred, if track.name.is_empty() { "Imported track" } else { &track.name })
}

pub(super) fn export(c: &Connection, args: &Value) -> Result<Value> {
    let id = str_arg(args, "id")?;
    let summary = required(c, id)?;
    if summary["state"] != "finished" {
        return Err(Error::bad("save the track before exporting it"));
    }
    let entry = entry_json(c, id)?.ok_or_else(|| Error::not_found("track entry is unavailable"))?;
    let title = entry["title"].as_str().unwrap_or("Track");
    let exact = matches!(summary["timing"].as_str(), Some("recorded" | "exact"));
    let track = GpxTrack {
        name: title.into(),
        active_ms: exact.then(|| summary["active_ms"].as_i64()).flatten(),
        started_ms: exact.then(|| parse_when(str_arg(&summary, "started_local").expect("track date")).ok())
            .flatten().map(|(_, t)| t * 1_000),
        ended_ms: exact.then(|| summary["ended_ms"].as_i64()).flatten(),
        distance_partial: summary["partial"] == true,
        segments: segments(c, id, 0)?.into_iter().map(|s| GpxTrackSegment {
            reason: s.reason,
            points: s.points.into_iter().map(|p| {
                let msl = p.height_reference.as_deref() == Some("msl");
                GpxTrackPoint {
                    lat: p.lat, lon: p.lon, time_ms: p.time_ms, elapsed_ms: p.elapsed_ms,
                    elevation: p.elevation.filter(|_| msl),
                    height_source: p.height_source.as_deref().filter(|_| msl).and_then(HeightSource::parse),
                }
            }).collect(),
        }).collect(),
    };
    let gpx = gpx::write_track(&track, opt_bool(args, "extensions")?.unwrap_or(true))
        .map_err(|e| Error::bad(e.message))?;
    Ok(json!({"name":title, "gpx":gpx, "all_points_timed":track.all_points_timed()}))
}

#[derive(Default)]
struct Elevation {
    source: Option<HeightSource>,
    run: Vec<(f64, f64)>,
    up: f64,
    down: f64,
    measured: bool,
    partial: bool,
    missing: bool,
}

impl Elevation {
    fn point(&mut self, distance: f64, height: Option<f64>, source: HeightSource) {
        let same = self.source == Some(source);
        if height.is_none() || !same {
            if !self.run.is_empty() {
                self.missing = true;
                self.flush();
            }
        }
        if let Some(height) = height {
            self.source = Some(source);
            // Bucket dense imports by a metre to bound the smoothing window
            // even with thousands of coincident or near-coincident samples.
            if let Some(last) = self.run.last_mut().filter(|p| (distance - p.0).abs() < 1.0) {
                *last = (distance, height);
            } else {
                self.run.push((distance, height));
            }
        } else {
            self.missing = true;
        }
    }

    fn segment_end(&mut self, drawn: bool) {
        self.partial |= drawn && self.missing;
        self.flush();
        self.missing = false;
    }

    fn flush(&mut self) {
        self.source = None;
        if self.run.len() < 2 {
            self.run.clear();
            return;
        }
        self.measured = true;
        let mut lo = 0;
        let smoothed = self.run.iter().map(|&(distance, _)| {
            while distance - self.run[lo].0 > 180.0 {
                lo += 1;
            }
            let (sum, weights) = self.run[lo..].iter().take_while(|&&p| p.0 - distance <= 180.0)
                .fold((0.0, 0.0), |(sum, weights), &(along, height)| {
                    let w = (-(along - distance).powi(2) / (2.0 * 60.0 * 60.0)).exp();
                    (sum + w * height, weights + w)
                });
            sum / weights
        });
        let (up, down) = climb(smoothed);
        self.up += up;
        self.down += down;
        self.run.clear();
    }
}

/// The same 3 m turning-point dead band as the app's route elevation profile.
fn climb(mut elevations: impl Iterator<Item = f64>) -> (f64, f64) {
    let Some(mut anchor) = elevations.next() else { return (0.0, 0.0) };
    let mut extreme = anchor;
    let mut direction = 0;
    let (mut up, mut down) = (0.0, 0.0);
    for next in elevations {
        match direction {
            0 if next >= anchor + 3.0 => { direction = 1; extreme = next; }
            0 if next <= anchor - 3.0 => { direction = -1; extreme = next; }
            1 if next >= extreme => extreme = next,
            1 if next <= extreme - 3.0 => {
                up += extreme - anchor;
                anchor = extreme;
                extreme = next;
                direction = -1;
            }
            -1 if next <= extreme => extreme = next,
            -1 if next >= extreme + 3.0 => {
                down += anchor - extreme;
                anchor = extreme;
                extreme = next;
                direction = 1;
            }
            _ => {}
        }
    }
    if direction == 1 { up += extreme - anchor; }
    if direction == -1 { down += anchor - extreme; }
    (up, down)
}
