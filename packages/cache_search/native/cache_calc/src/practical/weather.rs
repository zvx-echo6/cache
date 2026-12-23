use super::*;
use crate::dates;
use std::f64::consts::TAU;

pub(super) const FUNCTIONS: &[Function] = &[
    ("wind_chill", "wind_chill(air temperature, wind speed)", wind_chill),
    ("frostbite", "frostbite(air temperature, wind speed)", frostbite),
    ("heat_index", "heat_index(air temperature, relative humidity as a percent)", heat_index),
    ("heat_water", "heat_water(measured wet-bulb globe temperature, easy|moderate|hard[, hours])", heat_water),
    ("dewpoint", "dewpoint(air temperature, relative humidity as a percent)", dewpoint),
    ("lapse", "lapse(air temperature, starting elevation, target elevation, standard|dry)", lapse),
    ("sun", "sun(times, latitude, east longitude, date), sun(position|daylight_left, latitude, east longitude, date, UTC HH:MM), or sun(longitude, date, solar noon UTC HH:MM)", sun),
    ("moon", "moon(date[, UTC HH:MM]), moon(times, latitude, east longitude, date), or moon(position, latitude, east longitude, date, UTC HH:MM)", moon),
    ("utc", "utc(local HH:MM[, signed UTC offset HH:MM])", utc),
    ("morse", "morse(encode, text), morse(decode, dot-dash groups separated by spaces and /), or morse(prosign, SOS|AR|SK|CL)", morse),
];

fn wind_chill_f(a: &[&str], f: &mut Evaluator<'_>) -> Result<f64, String> {
    // https://www.weather.gov/ffc/wci
    let [temp, wind] = a else { return Err(ARGS.into()) };
    let t = f.quantity(temp, "°F")?;
    let v = f.n(wind, "mph")?;
    if t > 50.0 || v <= 3.0 { return Err("NWS formula applies at 50 °F or colder and above 3 mph".into()); }
    let speed = v.powf(0.16);
    Ok(35.74 + 0.6215 * t - 35.75 * speed + 0.4275 * t * speed)
}

fn wind_chill(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let chill = wind_chill_f(a, f)?;
    Ok(Answer::measure(chill, "°F", "NWS wind chill: 35.74 + 0.6215T − 35.75v^0.16 + 0.4275Tv^0.16, mph and °F")?
        .caution("Wind chill estimates exposed-skin heat loss. Use the NWS frostbite chart and protect exposed skin."))
}

fn frostbite(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // NWS Milwaukee/Sullivan publishes conservative screening thresholds.
    // https://www.weather.gov/mkx/wwa-wind_chill
    let chill = wind_chill_f(a, f)?;
    let band = if chill <= -48.0 { "within 5 min" }
        else if chill <= -32.0 { "within 10 min" }
        else if chill <= -18.0 { "within 30 min" }
        else { "outside the NWS 30-minute screening threshold" };
    Ok(Answer::text(format!("Wind chill = {} °F\nExposed-skin frostbite: {band}", round_sig(chill)),
        "NWS wind chill and exposed-skin frostbite screening thresholds")?
        .caution("Cover exposed skin and get warm. This is a screening estimate and cannot establish safe exposure time. Wet skin can cool faster."))
}

fn heat_water(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // US Army Public Health Center fact sheet, table 3, work/rest values only.
    // https://ph.health.mil/resources/disease-epi-heat-illness-factsheet.pdf#page=2
    type WorkRest = (f64, f64);
    const TABLE: [[WorkRest; 3]; 5] = [
        [(60.0, 0.5), (60.0, 0.75), (40.0, 0.75)],
        [(60.0, 0.5), (50.0, 0.75), (30.0, 1.0)],
        [(60.0, 0.75), (40.0, 0.75), (30.0, 1.0)],
        [(60.0, 0.75), (30.0, 0.75), (20.0, 1.0)],
        [(50.0, 1.0), (20.0, 1.0), (10.0, 1.0)],
    ];
    let [wbgt, workload, tail @ ..] = a else { return Err(ARGS.into()) };
    let wbgt = f.quantity(wbgt, "°F")?;
    if wbgt < 78.0 { return Err("the work/rest table begins at 78 °F WBGT".into()); }
    let category = [82.0, 85.0, 88.0, 90.0].iter().filter(|&&boundary| wbgt >= boundary).count();
    let column = table(&[("easy", 0), ("moderate", 1), ("hard", 2)], workload)?;
    let hours = match tail {
        [] => 1.0,
        [hours] => f.p(hours, "h")?,
        _ => return Err(ARGS.into()),
    };
    if hours > 4.0 { return Err("enter a duration of up to four hours for this table".into()); }
    let (work, water) = TABLE[category][column];
    Ok(Answer::readings(&[("WBGT category", (category + 1) as f64, ""), ("work per hour", work, "min"),
        ("rest per hour", 60.0 - work, "min"), ("fluid guideline", water, "US qt/h"),
        ("fluid for planned duration", water * hours, "US qt")], "Army work/rest and fluid table for acclimatized adults; fluid rate × hours")?
        .caution("Use measured WBGT, including humidity and radiant heat. This table assumes acclimatized adults and light clothing. Get shade and extra rest when needed. Do not exceed 1.5 US quarts/hour or 12/day under this guidance. Confusion or collapse in heat needs emergency help and immediate cooling."))
}

fn heat_index(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.wpc.ncep.noaa.gov/html/heatindex_equation.shtml
    let [temp, humidity] = a else { return Err(ARGS.into()) };
    let t = f.quantity(temp, "°F")?;
    let h = 100.0 * fraction(f, humidity)?;
    let simple = (t + 0.5 * (t + 61.0 + (t - 68.0) * 1.2 + h * 0.094)) / 2.0;
    let heat = if simple < 80.0 {
        simple
    } else {
        let regression = -42.379 + 2.04901523*t + 10.14333127*h - 0.22475541*t*h - 0.00683783*t*t - 0.05481717*h*h
            + 0.00122874*t*t*h + 0.00085282*t*h*h - 0.00000199*t*t*h*h;
        let adjustment = if h < 13.0 && (80.0..=112.0).contains(&t) {
            -(13.0-h)/4.0 * ((17.0-(t-95.0).abs())/17.0).sqrt()
        } else if h > 85.0 && (80.0..=87.0).contains(&t) {
            (h-85.0)/10.0 * (87.0-t)/5.0
        } else { 0.0 };
        regression + adjustment
    };
    Ok(Answer::measure(heat, "°F", "NWS heat index: Steadman approximation or Rothfusz regression with humidity adjustment")?
        .caution("Heat index assumes shade and light wind. Direct sun, exertion and heavy clothing can increase heat stress."))
}

fn dewpoint(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.weather.gov/media/epz/wxcalc/rhTdFromWetBulb.pdf
    let [temp, humidity] = a else { return Err(ARGS.into()) };
    let t = f.quantity(temp, "°C")?;
    if !(-45.0..=60.0).contains(&t) { return Err("outside the approximation's temperature range".into()); }
    let rh = positive(fraction(f, humidity)?, "relative humidity")?;
    let gamma = rh.ln() + 17.67 * t / (t + 243.5);
    Answer::measure(243.5 * gamma / (17.67 - gamma), "°C", "inverse Bolton saturation-vapour-pressure approximation")
}

fn lapse(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.grc.nasa.gov/www/k-12/airplane/atmosmet.html
    let [temp, from, to, kind] = a else { return Err(ARGS.into()) };
    let dt = table(&[("standard", 6.49), ("dry", 9.8)], kind)?;
    let estimate = f.quantity(temp, "°C")? - dt * (f.quantity(to, "m")? - f.quantity(from, "m")?) / 1000.0;
    Answer::measure(estimate, "°C", "temperature estimate = starting temperature − selected lapse rate × altitude change in km")
}

fn clock(value: &str) -> Option<i64> {
    let (hours, minutes) = value.split_once(':')?;
    if hours.len() != 2 || minutes.len() != 2 || !value.bytes().all(|x| x == b':' || x.is_ascii_digit()) {
        return None;
    }
    let h: i64 = hours.parse().ok()?;
    let m: i64 = minutes.parse().ok()?;
    (h < 24 && m < 60).then_some(h * 60 + m)
}

fn offset(text: &str) -> Option<i64> {
    if text == "Z" { return Some(0); }
    let (sign, hm) = text.split_at_checked(1)?;
    Some(match sign { "+" => clock(hm)?, "-" => -clock(hm)?, _ => return None })
}

fn utc_clock(minute: f64) -> String {
    let rounded = minute.round() as i64;
    let m = rounded.rem_euclid(1440);
    let day = rounded.div_euclid(1440);
    let time = format!("{:02}:{:02} UTC", m / 60, m % 60);
    match day {
        -1 => format!("{time} (previous UTC day)"),
        1 => format!("{time} (next UTC day)"),
        _ => time,
    }
}

fn utc(a: &[&str], _: &mut Evaluator<'_>, now: &str) -> Calc {
    let (time, zone) = match a {
        [time] => (*time, offset(now.get(19..).unwrap_or("").trim_start_matches(|c: char| c == '.' || c.is_ascii_digit()))),
        [time, zone] => (*time, offset(zone)),
        _ => return Err(ARGS.into()),
    };
    let minutes = clock(time).ok_or("use local time HH:MM")? - zone.ok_or("supply a signed UTC offset, such as -07:00")?;
    Answer::text(utc_clock(minutes as f64), "UTC = local clock minus signed local UTC offset")
}

/// NOAA General Solar Position Calculations, fractional-year approximation.
/// https://www.gml.noaa.gov/grad/solcalc/solareqns.PDF
fn sun_terms(day: i64, minutes: f64, now: &str) -> Option<(f64, f64)> {
    let year = dates::day_name(day)?.get(..4)?.parse::<i64>().ok()?;
    let jan = dates::day(&format!("{year:04}-01-01"), now)?;
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let y = TAU * ((day - jan) as f64 + (minutes - 720.0) / 1440.0) / if leap { 366.0 } else { 365.0 };
    let (s1, c1) = y.sin_cos();
    let (s2, c2) = (2.0*y).sin_cos();
    let (s3, c3) = (3.0*y).sin_cos();
    let eq = 229.18*(0.000075 + 0.001868*c1 - 0.032077*s1 - 0.014615*c2 - 0.040849*s2);
    let dec = 0.006918 - 0.399912*c1 + 0.070257*s1 - 0.006758*c2 + 0.000907*s2 - 0.002697*c3 + 0.00148*s3;
    Some((eq, dec))
}

fn sun(a: &[&str], f: &mut Evaluator<'_>, now: &str) -> Calc {
    if let ["longitude", date, time] = a {
        let day = dates::day(date, now).ok_or(ARGS)?;
        let minutes = clock(time).ok_or("use observed solar noon in UTC HH:MM")? as f64;
        let (eq, _) = sun_terms(day, minutes, now).ok_or(ARGS)?;
        let degrees = (720.0 - minutes - eq) / 4.0;
        return Answer::measure((degrees + 180.0).rem_euclid(360.0) - 180.0, "° east",
            "approximate longitude = (720 − UTC solar noon in minutes − equation of time) / 4");
    }
    let [kind, lat, lon, date, rest @ ..] = a else { return Err(ARGS.into()) };
    let lat = f.scalar(lat)?;
    let lon = f.scalar(lon)?;
    if lat.abs() > 90.0 || lon.abs() > 180.0 { return Err("coordinates are out of range".into()); }
    let lat = lat.to_radians();
    let day = dates::day(date, now).ok_or("use YYYY-MM-DD or today")?;
    let (minute, given) = match (*kind, rest) {
        ("times", []) => (720.0, false),
        ("position", [time]) => (clock(time).ok_or("use UTC HH:MM")? as f64, true),
        ("daylight_left", [time]) => (clock(time).ok_or("use UTC HH:MM")? as f64, true),
        _ => return Err(ARGS.into()),
    };
    let (eq, dec) = sun_terms(day, minute, now).ok_or(ARGS)?;
    let noon = 720.0 - 4.0 * lon - eq;
    let elevation = |ha: f64| (lat.sin() * dec.sin() + lat.cos() * dec.cos() * ha.cos()).clamp(-1.0, 1.0).asin();
    if *kind == "position" {
        let hour = ((minute - noon) / 4.0).to_radians();
        let az = 180.0 + hour.sin().atan2(hour.cos() * lat.sin() - dec.tan() * lat.cos()).to_degrees();
        return Answer::readings(&[("azimuth from true north", az.rem_euclid(360.0), "°"), ("elevation", elevation(hour).to_degrees(), "°")], "NOAA approximate solar position");
    }
    let hour_angle = |zenith: f64| {
        (zenith.to_radians().cos() - lat.sin() * dec.sin()) / (lat.cos() * dec.cos())
    };
    let rise = hour_angle(90.833);
    if !(-1.0..=1.0).contains(&rise) {
        return Answer::text(if rise > 1.0 { "Sun remains below the apparent horizon." } else { "Sun remains above the apparent horizon." }, "NOAA approximate solar position");
    }
    let day_span = 4.0 * rise.acos().to_degrees();
    if given {
        // The solar day centred at noon can straddle either UTC midnight.
        let offset = (minute - noon + 720.0).rem_euclid(1440.0) - 720.0;
        let minutes = if offset.abs() <= day_span { day_span - offset } else { 0.0 };
        return Answer::measure(minutes, "min", "remaining daylight in the apparent sunrise-to-sunset interval containing the requested time");
    }
    let mut result = format!("Sunrise {}\nSolar noon {}\nSunset {}", utc_clock(noon-day_span), utc_clock(noon), utc_clock(noon+day_span));
    let twilight = hour_angle(96.0);
    if (-1.0..=1.0).contains(&twilight) {
        let span = 4.0 * twilight.acos().to_degrees();
        result.push_str(&format!("\nCivil dawn {}\nCivil dusk {}", utc_clock(noon-span), utc_clock(noon+span)));
    }
    Answer::text(result, "NOAA approximate solar noon, apparent horizon and civil twilight")
}

fn moon(a: &[&str], f: &mut Evaluator<'_>, now: &str) -> Calc {
    if let [kind @ ("times" | "position"), lat, lon, date, rest @ ..] = a {
        let (lat, lon) = (f.scalar(lat)?, f.scalar(lon)?);
        if lat.abs() > 90.0 || lon.abs() > 180.0 { return Err("coordinates are out of range".into()); }
        let epoch = dates::day("1999-12-31", now).ok_or(ARGS)?;
        let day = dates::day(date, now).ok_or(ARGS)? - epoch;
        if day.abs() > 36_525 { return Err("the lunar model covers one century on either side of 2000".into()); }
        let sky = |minute: f64| lunar_sky(day as f64 + minute / 1440.0, lat.to_radians(), lon);
        const MODEL: &str = "Schlyter lunar orbit and perturbations, observer parallax and USNO apparent horizon";
        const NOTE: &str = "Approximate for a level horizon. Local terrain, cloud cover and twilight affect visible moonlight.";
        return match (*kind, rest) {
            ("position", [time]) => {
                let (altitude, clearance, lit) = sky(clock(time).ok_or(ARGS)? as f64);
                let visible = if clearance >= 0.0 { "above" } else { "below" };
                Ok(Answer::text(format!("Moon is {visible} the apparent horizon.\nGeometric elevation = {} °\nIlluminated fraction = {} %",
                    round_sig(altitude), round_sig(lit)), MODEL)?.caution(NOTE))
            }
            ("times", []) => {
                let mut crossings = Vec::new();
                let mut before = sky(0.0).1;
                for end in (10..=1440).step_by(10) {
                    let after = sky(end as f64).1;
                    if (before < 0.0) != (after < 0.0) {
                        let (mut lo, mut hi) = ((end - 10) as f64, end as f64);
                        for _ in 0..8 {
                            let midpoint = (lo + hi) / 2.0;
                            if (sky(midpoint).1 < 0.0) == (before < 0.0) { lo = midpoint; } else { hi = midpoint; }
                        }
                        let event = if before < 0.0 { "Moonrise" } else { "Moonset" };
                        crossings.push(format!("{event} {}", utc_clock((lo + hi) / 2.0)));
                    }
                    before = after;
                }
                let result = if crossings.is_empty() {
                    if before < 0.0 { "Moon remains below the apparent horizon on this UTC date.".into() }
                    else { "Moon remains above the apparent horizon on this UTC date.".into() }
                } else { crossings.join("\n") };
                Ok(Answer::text(result, MODEL)?.caution(NOTE))
            }
            _ => Err(ARGS.into()),
        };
    }
    // https://eclipse.gsfc.nasa.gov/phase/phases1901.html
    // https://eclipse.gsfc.nasa.gov/phase/phasecat.html
    let (date, time) = match a { [day] => (*day, 720), [day, time] => (*day, clock(time).ok_or(ARGS)?), _ => return Err(ARGS.into()) };
    let day = dates::day(date, now).ok_or(ARGS)?;
    let reference = dates::day("2000-01-06", now).ok_or(ARGS)?;
    let elapsed = (day - reference) as f64 + (time as f64 - 1094.0) / 1440.0;
    let age = elapsed.rem_euclid(29.530588853);
    let phase = age / 29.530588853;
    Answer::readings(&[("approximate age since new moon", age, "days"), ("approximate illuminated fraction", (1.0 - (phase * TAU).cos()) * 50.0, "%")],
        "mean synodic month from the 2000-01-06 18:14 UTC NASA new moon")
}

/// Geometric centre altitude, apparent upper-limb clearance, and percentage illuminated.
/// https://www.stjarnhimlen.se/comp/ppcomp.html (sections 4, 6–9, 12–14)
/// https://aa.usno.navy.mil/faq/RST_defs
fn lunar_sky(day: f64, lat: f64, lon: f64) -> (f64, f64, f64) {
    let rad = |degrees: f64| degrees.rem_euclid(360.0).to_radians();
    let node = rad(125.1228 - 0.0529538083 * day);
    let periapsis = rad(318.0634 + 0.1643573223 * day);
    let anomaly = rad(115.3654 + 13.0649929509 * day);
    let sun_anomaly = rad(356.0470 + 0.9856002585 * day);
    let sun_periapsis = rad(282.9404 + 4.70935e-5 * day);
    let sun_mean_longitude = sun_anomaly + sun_periapsis;
    let mean_longitude = anomaly + periapsis + node;
    let elongation = mean_longitude - sun_mean_longitude;
    let argument = mean_longitude - node;
    let inclination = 5.1454_f64.to_radians();
    let eccentricity = 0.054900_f64;
    let eccentric = anomaly + eccentricity * anomaly.sin() * (1.0 + eccentricity * anomaly.cos());
    let x = eccentric.cos() - eccentricity;
    let y = (1.0 - eccentricity.powi(2)).sqrt() * eccentric.sin();
    let true_argument = y.atan2(x) + periapsis;
    let (sin_node, cos_node) = node.sin_cos();
    let (sin_arg, cos_arg) = true_argument.sin_cos();
    let x_orbit = cos_node * cos_arg - sin_node * sin_arg * inclination.cos();
    let y_orbit = sin_node * cos_arg + cos_node * sin_arg * inclination.cos();
    let z_orbit = sin_arg * inclination.sin();

    let double_elongation = 2.0 * elongation;
    let dl: f64 = -1.274 * (anomaly - double_elongation).sin()
        + 0.658 * double_elongation.sin() - 0.186 * sun_anomaly.sin()
        - 0.059 * (2.0 * anomaly - double_elongation).sin()
        - 0.057 * (anomaly - double_elongation + sun_anomaly).sin()
        + 0.053 * (anomaly + double_elongation).sin()
        + 0.046 * (double_elongation - sun_anomaly).sin()
        + 0.041 * (anomaly - sun_anomaly).sin() - 0.035 * elongation.sin()
        - 0.031 * (anomaly + sun_anomaly).sin()
        - 0.015 * (2.0 * argument - double_elongation).sin()
        + 0.011 * (anomaly - 2.0 * double_elongation).sin();
    let db: f64 = -0.173 * (argument - double_elongation).sin()
        - 0.055 * (anomaly - argument - double_elongation).sin()
        - 0.046 * (anomaly + argument - double_elongation).sin()
        + 0.033 * (argument + double_elongation).sin() + 0.017 * (2.0 * anomaly + argument).sin();
    let ecliptic_lon = y_orbit.atan2(x_orbit) + dl.to_radians();
    let ecliptic_lat = z_orbit.asin() + db.to_radians();
    let distance = 60.2666 * x.hypot(y)
        - 0.58 * (anomaly - double_elongation).cos() - 0.46 * double_elongation.cos();
    let (slat, clat) = ecliptic_lat.sin_cos();
    let (slon, clon) = ecliptic_lon.sin_cos();
    let (sin_obliquity, cos_obliquity) = rad(23.4393 - 3.563e-7 * day).sin_cos();
    let ra = (clat * slon * cos_obliquity - slat * sin_obliquity).atan2(clat * clon);
    let dec = (clat * slon * sin_obliquity + slat * cos_obliquity).asin();
    let hour_angle = sun_mean_longitude + rad(180.0 + 360.0 * day.fract() + lon) - ra;
    let altitude = (lat.sin() * dec.sin() + lat.cos() * dec.cos() * hour_angle.cos()).clamp(-1.0, 1.0).asin();
    let centre = (distance * altitude.sin() - 1.0).atan2(distance * altitude.cos()).to_degrees();
    let upper_limb = centre + (0.2725 / distance).asin().to_degrees() + 34.0 / 60.0;
    let sun_longitude = sun_mean_longitude + rad(1.915) * sun_anomaly.sin() + rad(0.020) * (2.0 * sun_anomaly).sin();
    (centre, upper_limb, 50.0 * (1.0 - clat * (ecliptic_lon - sun_longitude).cos()))
}

const MORSE: [&str; 36] = [
    ".-", "-...", "-.-.", "-..", ".", "..-.", "--.", "....", "..", ".---", "-.-", ".-..", "--", "-.",
    "---", ".--.", "--.-", ".-.", "...", "-", "..-", "...-", ".--", "-..-", "-.--", "--..",
    "-----", ".----", "..---", "...--", "....-", ".....", "-....", "--...", "---..", "----.",
];

fn morse(a: &[&str], _: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.itu.int/rec/R-REC-M.1677/en
    // https://arrl.org/files/file/Morse/Talk_With_The_Hand_1.pdf#page=3
    // https://www.arrl.org/files/file/Intro%20to%20Emcomm%20Course/Updates%20to%20EC-001%2C%204th%20ed%2C%201st%20printing%202_6_13.pdf#page=2
    const CHARACTERS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    let [kind, message] = a else { return Err(ARGS.into()) };
    if message.is_empty() { return Err(ARGS.into()); }
    let symbol = |b: u8| CHARACTERS.iter().position(|&x| x == b).map(|i| MORSE[i]);
    let message_upper = message.to_ascii_uppercase();
    let answer = match *kind {
        "prosign" if matches!(message_upper.as_str(), "SOS" | "AR" | "SK" | "CL") => {
            let signs: String = message_upper.bytes().filter_map(symbol).collect();
            return Answer::text(signs, "ARRL Morse prosign sent as a single character without letter gaps");
        }
        "encode" => message.to_ascii_uppercase().bytes().map(|b| {
            if b == b' ' { Some("/") } else { symbol(b) }
        }).collect::<Option<Vec<_>>>().ok_or("Morse text supports ASCII letters, numbers and spaces")?.join(" "),
        "decode" => message.split_whitespace().map(|code| {
            if code == "/" { Some(' ') } else { MORSE.iter().position(|&value| value == code).map(|i| CHARACTERS[i] as char) }
        }).collect::<Option<String>>().ok_or("unknown Morse symbol")?,
        _ => return Err(ARGS.into()),
    };
    Answer::text(answer, "ITU-R M.1677 letters and digits")
}
