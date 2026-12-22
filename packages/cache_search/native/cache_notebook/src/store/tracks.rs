//! Local track geometry and its recording checkpoint. Every write is part of the
//! same SQLite transaction as the session or notebook entry that owns it.

use super::*;
use rusqlite::TransactionBehavior;
use serde::{Deserialize, Serialize};

mod walking;
pub(crate) mod exchange;

const BOOK_KEY: &str = "tracks_book:";
const MAX_POINTS: i64 = 500_000;
const MAX_BATCH: usize = 256;

pub(super) fn migrate(c: &mut Connection) -> Result<()> {
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS tracks(
             id TEXT PRIMARY KEY, version INTEGER NOT NULL DEFAULT 1,
             state TEXT NOT NULL CHECK(state IN ('recording','paused','finished')),
             started_local TEXT NOT NULL, ended_ms INTEGER, checkpoint_ms INTEGER NOT NULL,
             active_ms INTEGER NOT NULL DEFAULT 0, sampling TEXT NOT NULL, reason TEXT,
             epoch INTEGER NOT NULL DEFAULT 0, count INTEGER NOT NULL DEFAULT 0,
             metres REAL NOT NULL DEFAULT 0, partial INTEGER NOT NULL DEFAULT 0,
             ascent REAL, descent REAL, height_partial INTEGER NOT NULL DEFAULT 0,
             batch_id TEXT, last_write TEXT, timed INTEGER NOT NULL DEFAULT 0,
             lines INTEGER NOT NULL DEFAULT 0);
         CREATE UNIQUE INDEX IF NOT EXISTS tracks_one_session ON tracks((1)) WHERE state<>'finished';
         CREATE INDEX IF NOT EXISTS tracks_recovery ON tracks(batch_id) WHERE batch_id IS NOT NULL;
         CREATE TABLE IF NOT EXISTS track_segments(
             track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
             num INTEGER NOT NULL, epoch INTEGER NOT NULL, reason TEXT NOT NULL, PRIMARY KEY(track_id,num));
         CREATE TABLE IF NOT EXISTS track_points(
             track_id TEXT NOT NULL, seq INTEGER NOT NULL, segment INTEGER NOT NULL,
             lat REAL NOT NULL, lon REAL NOT NULL, time_ms INTEGER, elapsed_ms INTEGER, accuracy REAL,
             device_altitude REAL, vertical_accuracy REAL, elevation REAL, height_source TEXT, height_reference TEXT,
             PRIMARY KEY(track_id,seq),
             FOREIGN KEY(track_id,segment) REFERENCES track_segments(track_id,num) ON DELETE CASCADE);
         CREATE INDEX IF NOT EXISTS track_points_segment ON track_points(track_id,segment,seq);
         CREATE TABLE IF NOT EXISTS track_calibration(
             singleton INTEGER PRIMARY KEY CHECK(singleton=1), metres REAL NOT NULL, steps INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS track_walk(
             track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
             interval_id TEXT NOT NULL, from_ms INTEGER NOT NULL, to_ms INTEGER NOT NULL,
             steps INTEGER NOT NULL, approximate INTEGER NOT NULL, PRIMARY KEY(track_id,interval_id));
         CREATE TRIGGER IF NOT EXISTS track_entry_purge AFTER DELETE ON entries BEGIN
             DELETE FROM tracks WHERE id=OLD.id AND batch_id IS NULL AND state='finished';
         END;
         CREATE TRIGGER IF NOT EXISTS track_recovery_purge AFTER DELETE ON recovery_batches BEGIN
             DELETE FROM tracks WHERE batch_id=OLD.id;
         END;",
    )?;
    let old: bool = tx.query_row("SELECT NOT EXISTS(SELECT 1 FROM pragma_table_info('tracks') WHERE name='timing')", [], |r| r.get(0))?;
    if old {
        tx.execute_batch("ALTER TABLE tracks ADD COLUMN timing TEXT NOT NULL DEFAULT 'recorded';
                          ALTER TABLE tracks ADD COLUMN bounds_json TEXT;")?;
    }
    tx.execute("INSERT OR REPLACE INTO meta VALUES('schema_version',?1)", [SCHEMA_VERSION])?;
    tx.commit()?;
    Ok(())
}

pub(super) fn is_book(c: &Connection, id: &str) -> Result<bool> {
    Ok(c.query_row(
        "SELECT EXISTS(SELECT 1 FROM meta WHERE key=?1)", [format!("{BOOK_KEY}{id}")], |r| r.get(0),
    )?)
}

fn ensure_book(c: &Connection) -> Result<String> {
    let current: Option<String> = c.query_row(
        "SELECT n.id FROM notebooks n JOIN meta m ON m.key=?1||n.id ORDER BY n.created DESC LIMIT 1",
        [BOOK_KEY], |r| r.get(0),
    ).optional()?;
    if let Some(id) = current {
        return Ok(id);
    }
    let occupied: std::collections::HashSet<_> = all_notebooks(c)?.into_iter().map(|n| n.def.name.to_lowercase()).collect();
    let name = std::iter::once("Tracks".to_string())
        .chain((2..).map(|i| format!("Tracks ({i})")))
        .find(|n| !occupied.contains(&n.to_lowercase())).expect("finite list of names");
    let book = notebook_save_in(c, &json!({
        "def": {"name": name, "shape": {"sort": "recent"}, "fields": []},
        "template": "places", "private": true, "map": true
    }))?;
    let id = str_arg(&book, "id")?;
    c.execute("INSERT INTO meta VALUES(?1,'1')", [format!("{BOOK_KEY}{id}")])?;
    Ok(id.to_string())
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub(crate) struct Point {
    lat: f64,
    lon: f64,
    time_ms: Option<i64>,
    elapsed_ms: Option<i64>,
    accuracy: Option<f64>,
    device_altitude: Option<f64>,
    vertical_accuracy: Option<f64>,
    elevation: Option<f64>,
    height_source: Option<String>,
    height_reference: Option<String>,
}

impl Point {
    fn valid(&self) -> bool {
        (-90.0..=90.0).contains(&self.lat) && (-180.0..=180.0).contains(&self.lon)
            && self.elapsed_ms.is_none_or(|e| e >= 0)
            && [self.accuracy, self.vertical_accuracy].into_iter().flatten().all(|n| n.is_finite() && n >= 0.0)
            && [self.device_altitude, self.elevation].into_iter().flatten().all(|n| (-20_000.0..=100_000.0).contains(&n))
            && self.height_source.as_deref().is_none_or(|s| matches!(s, "device" | "terrain" | "gpx"))
            && self.height_reference.as_deref().is_none_or(|s| matches!(s, "msl" | "ellipsoid" | "unknown"))
            && (self.elevation.is_none() || (self.height_source.is_some() && self.height_reference.is_some()))
    }

    fn distance(&self, lat: f64, lon: f64) -> f64 {
        let half_lat = ((self.lat - lat).to_radians() / 2.0).sin();
        let half_lon = ((self.lon - lon).to_radians() / 2.0).sin();
        let h = half_lat * half_lat + self.lat.to_radians().cos() * lat.to_radians().cos() * half_lon * half_lon;
        12_742_000.0 * h.clamp(0.0, 1.0).sqrt().asin()
    }

    fn read(row: &Row) -> rusqlite::Result<Self> {
        Ok(Self {
            lat: row.get(1)?, lon: row.get(2)?, time_ms: row.get(3)?, elapsed_ms: row.get(4)?,
            accuracy: row.get(5)?, device_altitude: row.get(6)?, vertical_accuracy: row.get(7)?,
            elevation: row.get(8)?, height_source: row.get(9)?, height_reference: row.get(10)?,
        })
    }
}

pub(super) fn summary(c: &Connection, id: &str) -> Result<Option<Value>> {
    Ok(c.query_row(
        "SELECT state,started_local,ended_ms,checkpoint_ms,active_ms,sampling,reason,epoch,count,metres,partial,
                ascent,descent,height_partial,timed,lines,version,timing,COALESCE(bounds_json,'null') FROM tracks WHERE id=?1 AND batch_id IS NULL",
        [id], |r| Ok(json!({
            "id": id, "state": r.get::<_, String>(0)?, "started_local": r.get::<_, String>(1)?,
            "ended_ms": r.get::<_, Option<i64>>(2)?, "checkpoint_ms": r.get::<_, i64>(3)?,
            "active_ms": r.get::<_, i64>(4)?, "sampling": r.get::<_, String>(5)?,
            "reason": r.get::<_, Option<String>>(6)?, "epoch": r.get::<_, i64>(7)?,
            "count": r.get::<_, i64>(8)?, "metres": r.get::<_, f64>(9)?, "partial": r.get::<_, bool>(10)?,
            "ascent": r.get::<_, Option<f64>>(11)?, "descent": r.get::<_, Option<f64>>(12)?,
            "height_partial": r.get::<_, bool>(13)?, "timed": r.get::<_, i64>(14)?,
            "lines": r.get::<_, i64>(15)?, "version": r.get::<_, i64>(16)?,
            "timing": r.get::<_, String>(17)?,
            "bounds": serde_json::from_str::<Value>(&r.get::<_, String>(18)?).unwrap_or(Value::Null),
        })),
    ).optional()?)
}

fn required(c: &Connection, id: &str) -> Result<Value> {
    summary(c, id)?.ok_or_else(|| Error::not_found("track is unavailable"))
}

fn session(c: &Connection) -> Result<Option<String>> {
    Ok(c.query_row("SELECT id FROM tracks WHERE state<>'finished'", [], |r| r.get(0)).optional()?)
}

fn integer(args: &Value, key: &str) -> Result<i64> {
    args[key].as_i64().ok_or_else(|| Error::bad(format!("{key} must be an integer")))
}

fn sampling(args: &Value) -> Result<&str> {
    let name = str_arg(args, "sampling")?;
    if matches!(name, "balanced" | "detail" | "saver") { Ok(name) } else { Err(Error::bad("unknown sampling preset")) }
}

fn start(c: &Connection, args: &Value) -> Result<Value> {
    if let Some(id) = session(c)? {
        return required(c, &id);
    }
    let local = str_arg(args, "started_local")?;
    let (_, start) = parse_when(local)?;
    let at = integer(args, "checkpoint_ms")?;
    if at.div_euclid(1000) != start {
        return Err(Error::bad("start and checkpoint must refer to the same second"));
    }
    let id = new_id();
    c.execute(
        "INSERT INTO tracks(id,state,started_local,checkpoint_ms,sampling) VALUES(?1,'recording',?2,?3,?4)",
        params![id, local, at, sampling(args)?],
    )?;
    required(c, &id)
}

fn recover(c: &Connection) -> Result<Value> {
    let Some(id) = session(c)? else { return Ok(json!({})) };
    c.execute(
        "UPDATE tracks SET state='paused',reason='interrupted',partial=1,epoch=epoch+1,last_write=NULL
         WHERE id=?1 AND state='recording'", [&id],
    )?;
    required(c, &id)
}

fn resume(c: &Connection, args: &Value) -> Result<Value> {
    let id = str_arg(args, "id")?;
    let previous = required(c, id)?;
    let epoch = integer(args, "epoch")?;
    if previous["state"] == "recording" && previous["epoch"] == epoch.saturating_add(1) {
        return Ok(previous);
    }
    let changed = c.execute(
        "UPDATE tracks SET state='recording',reason=NULL,epoch=epoch+1,last_write=NULL,sampling=?3
         WHERE id=?1 AND state='paused' AND epoch=?2", params![id, epoch, sampling(args)?],
    )?;
    if changed == 0 {
        return Err(Error::conflict("track is no longer paused at this checkpoint"));
    }
    required(c, id)
}

#[derive(Deserialize)]
struct Sample {
    #[serde(flatten)]
    point: Point,
    #[serde(default)]
    break_before: Option<String>,
}

/// A checkpoint and all delivered points in that batch are committed together.
/// A caller retains the same write token until it receives the result.
fn checkpoint(c: &Connection, args: &Value, pause: bool) -> Result<Value> {
    let id = str_arg(args, "id")?;
    let previous = required(c, id)?;
    let write = str_arg(args, "write")?;
    if !valid_id(write) {
        return Err(Error::bad("invalid checkpoint token"));
    }
    let epoch = integer(args, "epoch")?;
    if previous["epoch"] != epoch {
        return Err(Error::conflict("recording interval has changed"));
    }
    let last: Option<String> = c.query_row("SELECT last_write FROM tracks WHERE id=?1", [id], |r| r.get(0))?;
    if last.as_deref() == Some(write) {
        return Ok(previous);
    }
    if previous["state"] != "recording" {
        return Err(Error::conflict("track is not recording"));
    }
    let active = integer(args, "active_ms")?;
    let at = integer(args, "checkpoint_ms")?;
    let count = previous["count"].as_i64().expect("count");
    let points: Vec<Sample> = serde_json::from_value(args["points"].clone())?;
    if active < previous["active_ms"].as_i64().expect("duration") || integer(args, "count")? != count
        || points.len() > MAX_BATCH || count + points.len() as i64 > MAX_POINTS
    {
        return Err(Error::conflict("checkpoint is out of order or exceeds the point limit"));
    }
    let mut last: Option<(i64, f64, f64, i64, i64)> = c.query_row(
        "SELECT segment,lat,lon,time_ms,elapsed_ms FROM track_points WHERE track_id=?1 ORDER BY seq DESC LIMIT 1",
        [id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
    ).optional()?;
    let mut segment: i64 = last.as_ref().map_or(-1, |p| p.0);
    let mut size: i64 = c.query_row("SELECT count(*) FROM track_points WHERE track_id=?1 AND segment=?2",
        params![id, segment], |r| r.get(0))?;
    let mut metres = previous["metres"].as_f64().expect("distance");
    let mut lines = previous["lines"].as_i64().expect("line count");
    let mut partial = previous["partial"] == true || args["partial"] == true;
    let mut extent = exchange::Bounds::from_json(&previous["bounds"]);
    let prior_epoch: Option<i64> = c.query_row(
        "SELECT MAX(num) FROM track_segments WHERE track_id=?1 AND epoch=?2", params![id, epoch], |r| r.get(0),
    )?;
    for (i, sample) in points.iter().enumerate() {
        let point = &sample.point;
        let time = point.time_ms.ok_or_else(|| Error::bad("recorded point needs a fix time"))?;
        let elapsed = point.elapsed_ms.ok_or_else(|| Error::bad("recorded point needs an elapsed offset"))?;
        let new_epoch = i == 0 && prior_epoch.is_none();
        if !point.valid() || elapsed > active || last.is_some_and(|p| elapsed < p.4 || (!new_epoch && time <= p.3)) {
            return Err(Error::bad("invalid or out-of-order recorded point"));
        }
        let reason = match sample.break_before.as_deref() {
            Some("gap") => { partial = true; Some("gap") }
            None if new_epoch && epoch > 0 => Some("resume"),
            None if last.is_none() => Some("start"),
            None => None,
            _ => return Err(Error::bad("invalid segment break reason")),
        };
        if let Some(reason) = reason {
            segment += 1;
            c.execute("INSERT INTO track_segments VALUES(?1,?2,?3,?4)", params![id, segment, epoch, reason])?;
            size = 0;
        } else if let Some((_, lat, lon, _, _)) = last {
            metres += point.distance(lat, lon);
        }
        insert_point(c, id, count + i as i64, segment, point)?;
        extent.add(point.lat, point.lon);
        size += 1;
        lines += i64::from(size == 2);
        last = Some((segment, point.lat, point.lon, time, elapsed));
    }
    let preset = if args.get("sampling").is_some() { sampling(args)? } else { str_arg(&previous, "sampling")? };
    let reason = if pause { Some(str_arg(args, "reason")?) } else { None };
    if reason.is_some_and(|v| !matches!(v, "paused" | "permission" | "service" | "stream" | "write")) {
        return Err(Error::bad("invalid pause reason"));
    }
    c.execute(
        "UPDATE tracks SET checkpoint_ms=?2,active_ms=?3,count=count+?4,timed=timed+?4,metres=?5,
          lines=?6,partial=?7,last_write=?8,state=?9,reason=?10,bounds_json=?11,sampling=?12 WHERE id=?1",
        params![id, at, active, points.len() as i64, metres, lines, partial, write,
                if pause { "paused" } else { "recording" }, reason, extent.json(), preset],
    )?;
    required(c, id)
}

fn insert_point(c: &Connection, id: &str, seq: i64, segment: i64, p: &Point) -> Result<()> {
    c.execute(
        "INSERT INTO track_points VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)",
        params![id, seq, segment, p.lat, p.lon, p.time_ms, p.elapsed_ms, p.accuracy,
                p.device_altitude, p.vertical_accuracy, p.elevation, p.height_source, p.height_reference],
    )?;
    Ok(())
}

#[derive(Serialize)]
struct Segment {
    reason: String,
    points: Vec<Point>,
}

fn segments(c: &Connection, id: &str, from: i64) -> Result<Vec<Segment>> {
    let mut st = c.prepare(
        "SELECT s.reason,p.lat,p.lon,p.time_ms,p.elapsed_ms,p.accuracy,p.device_altitude,p.vertical_accuracy,
                p.elevation,p.height_source,p.height_reference,p.segment
         FROM track_points p JOIN track_segments s ON s.track_id=p.track_id AND s.num=p.segment
         WHERE p.track_id=?1 AND p.seq>=?2 ORDER BY p.seq",
    )?;
    let mut segments = Vec::new();
    let mut points = Vec::new();
    let mut previous = None;
    let mut reason = String::new();
    let mut rows = st.query(params![id, from])?;
    while let Some(row) = rows.next()? {
        let segment = row.get::<_, i64>(11)?;
        if previous != Some(segment) {
            if previous.is_some() {
                segments.push(Segment { reason, points: std::mem::take(&mut points) });
            }
            previous = Some(segment);
            reason = row.get(0)?;
        }
        points.push(Point::read(row)?);
    }
    if !points.is_empty() {
        segments.push(Segment { reason, points });
    }
    Ok(segments)
}

fn geometry(c: &Connection, id: &str, from: i64) -> Result<Value> {
    let summary = required(c, id)?;
    let first_continues: bool = c.query_row(
        "SELECT EXISTS(SELECT 1 FROM track_points p JOIN track_points q USING(track_id,segment)
                       WHERE p.track_id=?1 AND p.seq=?2 AND q.seq=?2-1)", params![id, from], |r| r.get(0),
    )?;
    Ok(json!({"track": summary, "segments": segments(c, id, from)?, "first_continues": first_continues}))
}

fn unique_title(c: &Connection, book: &str, base: &str) -> Result<String> {
    let mut st = c.prepare("SELECT title FROM entries WHERE notebook_id=?1 AND title IS NOT NULL")?;
    let occupied = st.query_map([book], |r| r.get::<_, String>(0))?
        .map(|r| r.map(|s| s.to_lowercase())).collect::<rusqlite::Result<std::collections::HashSet<_>>>()?;
    Ok(std::iter::once(base.chars().take(MAX_TITLE).collect::<String>())
        .chain((2..).map(|i| {
            let suffix = format!(" ({i})");
            format!("{}{suffix}", base.chars().take(MAX_TITLE - suffix.len()).collect::<String>())
        }))
        .find(|title| !occupied.contains(&title.to_lowercase())).expect("finite list of titles"))
}

fn attach(c: &Connection, id: &str, start: &str, title: &str) -> Result<Value> {
    let book = ensure_book(c)?;
    let title = unique_title(c, &book, title)?;
    Ok(entry_save_in(c, &json!({
        "id": id, "notebook_id": book, "occurred_at": start, "title": title, "private": true
    }))?.0)
}

fn finalize(c: &Connection, args: &Value) -> Result<Value> {
    let id = str_arg(args, "id")?;
    if let Some(entry) = entry_json(c, id)? {
        return if entry.get("track").is_some() { Ok(entry) } else { Err(Error::conflict("entry is not a track")) };
    }
    let previous = required(c, id)?;
    if previous["state"] != "paused" {
        return Err(Error::conflict("pause and flush before saving the track"));
    }
    if previous["lines"] == 0 {
        return Err(Error::bad("No path recorded"));
    }
    let start = str_arg(&previous, "started_local")?;
    let title = opt_text(args, "title", MAX_TITLE)?.unwrap_or_else(|| format!("Track {} {}", &start[..10], &start[11..16]));
    let bounds = exchange::bounds(c, id)?;
    let climb = |key: &str| args[key].as_f64().filter(|v| v.is_finite() && *v >= 0.0);
    if let Some(terrain) = args["terrain"].as_array() {
        if terrain.len() > previous["count"].as_i64().unwrap_or(0) as usize {
            return Err(Error::bad("too many terrain samples"));
        }
        let mut update = c.prepare("UPDATE track_points SET elevation=?3,height_source='terrain',height_reference='msl'
             WHERE track_id=?1 AND seq=?2 AND elevation IS NULL")?;
        for height in terrain {
            let seq = integer(height, "seq")?;
            let value = height["metres"].as_f64().filter(|v| (-20_000.0..=100_000.0).contains(v))
                .ok_or_else(|| Error::bad("invalid terrain elevation"))?;
            if update.execute(params![id, seq, value])? == 0 {
                return Err(Error::bad("terrain sample has no matching empty point"));
            }
        }
    }
    c.execute(
        "UPDATE tracks SET state='finished',ended_ms=checkpoint_ms,reason=NULL,last_write=NULL,ascent=?2,descent=?3,height_partial=?4,bounds_json=?5 WHERE id=?1",
        params![id, climb("ascent"), climb("descent"), args["height_partial"] == true, bounds],
    )?;
    attach(c, id, start, &title)
}

fn visible(c: &Connection) -> Result<Value> {
    let ids = ids_of(c,
        "SELECT e.id FROM entries e JOIN notebooks n ON n.id=e.notebook_id JOIN tracks t ON t.id=e.id
         WHERE n.map=1 AND e.draft=0 AND t.lines>0 AND COALESCE(json_extract(e.app_props,'$.on_map'),1)=1
         ORDER BY e.occurred_ts DESC,e.created DESC", &[])?;
    let entries = ids.iter().filter_map(|id| entry_json(c, id).transpose()).collect::<Result<Vec<_>>>()?;
    Ok(json!({"entries": entries}))
}

pub(crate) fn call(c: &mut Connection, op: &str, args: &Value) -> Result<Value> {
    match op {
        "track_geometry" => return geometry(c, str_arg(args, "id")?, args["from"].as_i64().unwrap_or(0).max(0)),
        "track_visible" => return visible(c),
        "track_export" => return exchange::export(c, args),
        _ => {}
    }
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let result = match op {
        "track_calibration" => walking::calibration(&tx, args)?,
        "track_walk" => walking::interval(&tx, args)?,
        "track_preferences" => {
            if args.get("sampling").is_some() {
                tx.execute("INSERT OR REPLACE INTO meta VALUES('track_sampling',?1)", [sampling(args)?])?;
            }
            let name: Option<String> = tx.query_row("SELECT value FROM meta WHERE key='track_sampling'", [], |r| r.get(0)).optional()?;
            if args["scope_seen"] == true {
                tx.execute("INSERT OR IGNORE INTO meta VALUES('track_scope_seen','1')", [])?;
            }
            let seen: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM meta WHERE key='track_scope_seen')", [], |r| r.get(0))?;
            json!({"sampling": name.as_deref().unwrap_or("balanced"), "scope_seen": seen})
        }
        "track_start" => start(&tx, args)?,
        "track_recover" => recover(&tx)?,
        "track_checkpoint" => checkpoint(&tx, args, false)?,
        "track_pause" => checkpoint(&tx, args, true)?,
        "track_resume" => resume(&tx, args)?,
        "track_reject_checkpoint" => {
            let id = str_arg(args, "id")?;
            // A permanently invalid batch never reached the point table. Pause
            // at the durable geometry even if another checkpoint changed the count.
            tx.execute(
                "UPDATE tracks SET state='paused',reason='write',partial=1,
                 active_ms=MAX(active_ms,?2),checkpoint_ms=MAX(checkpoint_ms,?3)
                 WHERE id=?1 AND state<>'finished'",
                params![id, integer(args, "active_ms")?, integer(args, "checkpoint_ms")?],
            )?;
            required(&tx, id)?
        }
        "track_finalize" => finalize(&tx, args)?,
        "track_discard" => {
            tx.execute("DELETE FROM tracks WHERE id=?1 AND state<>'finished'", [str_arg(args, "id")?])?;
            json!({})
        }
        _ => return Err(Error::bad("unknown track operation")),
    };
    tx.commit()?;
    Ok(result)
}

pub(super) fn copy(c: &Connection, from: &str, to: &str) -> Result<()> {
    c.execute(
        "INSERT INTO tracks SELECT ?2,version,state,started_local,ended_ms,checkpoint_ms,active_ms,sampling,reason,epoch,
             count,metres,partial,ascent,descent,height_partial,NULL,last_write,timed,lines,timing,bounds_json FROM tracks WHERE id=?1",
        params![from, to],
    )?;
    c.execute("INSERT INTO track_walk SELECT ?2,interval_id,from_ms,to_ms,steps,approximate FROM track_walk WHERE track_id=?1", params![from, to])?;
    c.execute("INSERT INTO track_segments SELECT ?2,num,epoch,reason FROM track_segments WHERE track_id=?1", params![from, to])?;
    c.execute(
        "INSERT INTO track_points SELECT ?2,seq,segment,lat,lon,time_ms,elapsed_ms,accuracy,device_altitude,
          vertical_accuracy,elevation,height_source,height_reference FROM track_points WHERE track_id=?1", params![from, to],
    )?;
    Ok(())
}
