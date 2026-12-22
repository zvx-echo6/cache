//! Device-only walking data. Nothing in this table is part of the entry,
//! geometry, notebook wire formats or an exported GPX file.

use super::*;

pub(super) fn calibration(c: &Connection, args: &Value) -> Result<Value> {
    if !args.as_object().is_none_or(|args| args.is_empty()) {
        let metres = args["metres"].as_f64().filter(|d| *d > 0.0 && *d <= 10_000.0)
            .ok_or_else(|| Error::bad("calibration needs a positive measured distance"))?;
        let steps = args["steps"].as_i64().filter(|n| (1..=100_000).contains(n))
            .ok_or_else(|| Error::bad("calibration needs a positive step count"))?;
        c.execute("INSERT OR REPLACE INTO track_calibration VALUES(1,?1,?2)", params![metres, steps])?;
    }
    Ok(c.query_row(
        "SELECT metres,steps FROM track_calibration WHERE singleton=1", [],
        |r| Ok(json!({"metres":r.get::<_, f64>(0)?, "steps":r.get::<_, i64>(1)?})),
    ).optional()?.unwrap_or_else(|| json!({})))
}

pub(super) fn interval(c: &Connection, args: &Value) -> Result<Value> {
    let id = str_arg(args, "id")?;
    required(c, id)?;
    if let Some(key) = args.get("interval") {
        let key = key.as_str().filter(|k| valid_id(k)).ok_or_else(|| Error::bad("invalid walking interval ID"))?;
        let from = integer(args, "from_ms")?;
        let to = integer(args, "to_ms")?;
        let steps = integer(args, "steps")?;
        if to < from || !(0..=20_000_000).contains(&steps) {
            return Err(Error::bad("invalid walking interval"));
        }
        c.execute(
            "INSERT INTO track_walk VALUES(?1,?2,?3,?4,?5,?6)
             ON CONFLICT(track_id,interval_id) DO UPDATE SET
                 to_ms=excluded.to_ms,steps=excluded.steps,approximate=excluded.approximate
             WHERE excluded.from_ms=track_walk.from_ms AND excluded.to_ms>=track_walk.to_ms",
            params![id, key, from, to, steps, args["approximate"] == true],
        )?;
    }
    Ok(c.query_row(
        "SELECT coalesce(sum(steps),0),coalesce(max(approximate),0) FROM track_walk WHERE track_id=?1",
        [id], |r| Ok(json!({"steps":r.get::<_, i64>(0)?, "approximate":r.get::<_, bool>(1)?})),
    )?)
}
