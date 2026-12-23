use super::*;
use std::f64::consts::PI;

pub(super) const FUNCTIONS: &[Function] = &[
    ("rain", "rain(roof footprint area, rain depth[, collection efficiency])", rain),
    ("tank", "tank(cylinder|well, diameter, water depth) or tank(box, length, width, water depth)", tank),
    ("water", "water(group|drinking, people, days)", water),
    ("head", "head(pressure, height) or head(height, pressure)", head),
    ("snow_water", "snow_water(snow volume[, snow-to-water ratio])", snow_water),
    ("ram_pump", "ram_pump(drive flow, fall, lift[, pump efficiency])", ram_pump),
    ("boil", "boil(elevation)", boil),
    ("bleach", "bleach(water volume, sodium hypochlorite strength, clear|cloudy|cold)", bleach),
    ("shock", "shock(water volume)", shock),
    ("iodine", "iodine(water volume, clear|cloudy)", iodine),
    ("latrine", "latrine(camp, people) or latrine(cathole)", latrine),
    ("mix", "mix(main liquid volume, main-to-additive ratio)", mix),
    ("dilute", "dilute(stock strength, target strength, finished volume)", dilute),
    ("percent", "percent(fraction or percent, mass) or percent(concentration, percent)", percent),
];

fn rain(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.twdb.texas.gov/innovativewater/rainwater/roofrunoff.asp
    let [area, depth, rest @ ..] = a else { return Err(ARGS.into()) };
    let efficiency = match rest { [] => 0.85, [e] => fraction(f, e)?, _ => return Err(ARGS.into()) };
    Answer::measure(f.p(area, "m^2")? * f.n(depth, "mm")? * efficiency, "L", "litres = roof footprint in m² × rain in mm × collection efficiency")
}

fn tank(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let (m3, formula) = match a {
        ["cylinder" | "well", d, h] => (PI * (f.p(d, "m")? / 2.0).powi(2) * f.n(h, "m")?, "volume = π × (diameter / 2)² × water depth"),
        ["box", l, w, h] => (f.p(l, "m")? * f.p(w, "m")? * f.n(h, "m")?, "volume = length × width × water depth"),
        _ => return Err(ARGS.into()),
    };
    Answer::measure(m3 * 1000.0, "L", formula)
}

fn water(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Sphere WASH minimum water quantities, 2018 Handbook (pp. 106, 129).
    // https://sanihub.info/wp-content/uploads/2022/11/SPHERE-Sphere-handbook-2018.pdf
    let [kind, people, days] = a else { return Err(ARGS.into()) };
    let (min, max) = match *kind { "group" => (7.5, 15.0), "drinking" => (2.5, 3.0), _ => return Err(ARGS.into()) };
    let person_days = count(f, people)? * f.p(days, "day")?;
    Answer::readings(&[("lower estimate", min * person_days, "L"), ("upper estimate", max * person_days, "L")], "water = people × days × Sphere litres per person-day")
}

fn head(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    const PA_PER_M: f64 = 9_806.65;
    match a {
        ["pressure", height] => Answer::measure(f.n(height, "m")? * PA_PER_M / 6894.757293168, "psi", "pressure = fresh-water density × standard gravity × height"),
        ["height", pressure] => Answer::measure(f.n(pressure, "Pa")? / PA_PER_M, "m", "height = pressure / (fresh-water density × standard gravity)"),
        _ => Err(ARGS.into()),
    }
}

fn snow_water(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // NWS describes 10:1 as a rough historic rule, with wetter and drier snow varying widely.
    // https://www.weather.gov/arx/why_snowratios
    match a {
        [volume] => {
            let snow = f.n(volume, "L")?;
            Answer::readings(&[("10:1 estimate", snow / 10.0, "L"), ("20:1 scenario", snow / 20.0, "L"), ("5:1 scenario", snow / 5.0, "L")], "water volume = snow volume / snow-to-water ratio")
        }
        [volume, ratio] => Answer::measure(f.n(volume, "L")? / positive(f.scalar(ratio)?, "ratio")?, "L", "water volume = snow volume / snow-to-water ratio"),
        _ => Err(ARGS.into()),
    }
}

fn ram_pump(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://lgpress.clemson.edu/journal/homemade-hydraulic-ram-pump-for-livestock-water/
    let [flow, fall, lift, tail @ ..] = a else { return Err(ARGS.into()) };
    let efficiency = match tail { [] => 0.6, [e] => fraction(f, e)?, _ => return Err(ARGS.into()) };
    let flow = f.p(flow, "L/min")?;
    let fall = f.p(fall, "m")?;
    let lift = f.p(lift, "m")?;
    if fall > lift { return Err("lift must be at least the drive fall".into()); }
    Answer::measure(flow * fall / lift * efficiency, "L/min", "delivery = drive flow × drive fall / delivery lift × efficiency (Clemson planning default 60%)")
}

fn boil(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Standard troposphere pressure model and the NIST water-vapour Antoine fit.
    // https://www.grc.nasa.gov/www/k-12/airplane/atmosmet.html
    // https://webbook.nist.gov/cgi/cbook.cgi?ID=C7732185&Mask=4&Type=ANTOINE
    // https://www.cdc.gov/water-emergency/about/index.html
    // https://www.epa.gov/ground-water-and-drinking-water/emergency-disinfection-drinking-water
    let [height] = a else { return Err(ARGS.into()) };
    let h = f.quantity(height, "m")?;
    if !(-500.0..=9000.0).contains(&h) { return Err("elevation is outside the terrestrial model range".into()); }
    let pressure_bar = 1.01325 * (1.0 - 2.25577e-5 * h).powf(5.25588);
    let (aa, b, c) = if pressure_bar > 1.0 { (5.08354, 1663.125, -45.622) } else { (5.0768, 1659.793, -45.854) };
    let temp_c = b / (aa - pressure_bar.log10()) - c - 273.15;
    // Use the more conservative EPA threshold in feet rather than CDC's 6,500 ft.
    let minutes = if h > 5000.0 * 0.3048 { 3.0 } else { 1.0 };
    Ok(Answer::readings(&[("estimated boiling point", temp_c, "°C"), ("rolling boil for disinfection", minutes, "min")], "standard-atmosphere pressure and water vapour pressure fit, with EPA rolling-boil time")?
        .caution("Boiling does not remove fuel or toxic chemicals. Use a safe alternative source if contamination is suspected."))
}

fn bleach(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.cdc.gov/water-emergency/about/index.html
    let [water, strength, kind] = a else { return Err(ARGS.into()) };
    let unit = if assumptions(water).contains(&crate::US_NOTE) { "quart" } else { "L" };
    let volume = f.p(water, unit)?;
    let strength = fraction(f, strength)?;
    if !(0.05..=0.09).contains(&strength) { return Err("this CDC table applies to 5%–9% sodium hypochlorite".into()); }
    let factor = match *kind { "clear" => 1.0, "cloudy" | "cold" | "colored" => 2.0, _ => return Err(ARGS.into()) };
    Ok(Answer::readings(&[("unscented bleach", (2.0 * volume * factor).ceil(), "drops"), ("stock strength", strength * 100.0, "%")], "CDC fallback for 5%–9% sodium hypochlorite: 2 drops per litre or US quart, 8 per US gallon; double for cloudy, coloured or very cold water")?
        .caution("Follow the product label's drinking-water directions first. Use regular unscented bleach suitable for disinfection. Filter cloudy water, stir and wait at least 30 minutes. Bleach alone is unreliable against parasites such as Cryptosporidium. Use safe bottled or boiled water when possible. Chemicals and fuel are not removed."))
}

fn shock(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.epa.gov/ground-water-and-drinking-water/emergency-disinfection-drinking-water
    let [water] = a else { return Err(ARGS.into()) };
    let water_l = f.p(water, "L")?;
    Ok(Answer::readings(&[("prepared stock to add", water_l * 10.0, "mL"), ("water to treat", water_l, "L")], "EPA recipe uses one part prepared stock per 100 parts drinking water")?
        .caution("Wear eye protection and make stock in a ventilated area. Use one heaping teaspoon (about ¼ oz) of high-test granular calcium hypochlorite for 2 US gallons of water. Use a product approved for this purpose, without additives or algaecide, and follow its label. Then measure the stock above into the water to treat. Wait at least 30 minutes. A slight chlorine smell is expected. Calcium hypochlorite alone is unreliable against parasites such as Cryptosporidium. Use safe bottled or boiled water when possible. Chemicals and fuel are not removed."))
}

fn iodine(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.epa.gov/ground-water-and-drinking-water/emergency-disinfection-drinking-water
    // https://www.cdc.gov/water-emergency/about/
    let [water, kind] = a else { return Err(ARGS.into()) };
    let drops = match *kind { "clear" => 5.0, "cloudy" | "colored" => 10.0, _ => return Err(ARGS.into()) };
    // The EPA publishes equal rates for a US quart and litre. Use the
    // explicit US-volume convention for US units, and litres for metric.
    let target = if assumptions(water).contains(&crate::US_NOTE) { "quart" } else { "L" };
    let volume = f.p(water, target)?;
    Ok(Answer::measure((volume * drops).ceil(), "drops", "EPA 2% iodine tincture: 5 drops per US quart or litre, double for cloudy or coloured water")?
        .caution("Use 2% tincture of iodine and wait 30 minutes. Avoid during pregnancy, with thyroid disease or iodine hypersensitivity, and for long-term use. Iodine alone is unreliable against parasites such as Cryptosporidium. Use safe bottled or boiled water when possible. Chemicals and fuel are not removed."))
}

fn latrine(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Sphere Handbook (2018), WASH 3.2. https://sanihub.info/wp-content/uploads/2022/11/SPHERE-Sphere-handbook-2018.pdf
    // https://lnt.org/learn/principle-3
    match a {
        ["camp", people] => Ok(Answer::readings(&[("toilets", (count(f, people)? / 20.0).ceil(), ""), ("default separation from water sources", 30.0, "m"), ("pit above groundwater", 1.5, "m")], "Sphere WASH communal toilet planning")?
            .caution("Check soil permeability, local rules and flood risk. Greater separation is needed in fissured rock or limestone.")),
        ["cathole"] => Answer::readings(&[("minimum separation from water, trails and camp", 200.0, "ft"), ("typical depth from", 6.0, "in"), ("typical depth to", 8.0, "in")], "Leave No Trace cathole guidance"),
        _ => Err(ARGS.into()),
    }
}

fn mix(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [liquid, ratio] = a else { return Err(ARGS.into()) };
    let ratio = ratio.strip_suffix(":1").unwrap_or(ratio);
    let ml = f.n(liquid, "mL")? / positive(f.scalar(ratio)?, "ratio")?;
    Ok(Answer::measure(ml, "mL", "additive = main liquid volume / main-to-additive ratio")?
        .caution("Use the ratio specified by the product label or engine manual."))
}

fn dilute(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [stock, target, volume] = a else { return Err(ARGS.into()) };
    let read = |f: &mut Evaluator<'_>, s: &str| {
        if let Some(x) = s.strip_suffix("ppm") {
            let ppm = f.scalar(x.trim())?;
            if (0.0..=1_000_000.0).contains(&ppm) { Ok(ppm / 1e6) } else { Err(ARGS.into()) }
        } else {
            fraction(f, s)
        }
    };
    let stock = positive(read(f, stock)?, "stock strength")?;
    let target = read(f, target)?;
    let volume = f.p(volume, "mL")?;
    if target > stock { return Err("target concentration exceeds stock".into()); }
    let concentrate = volume * target / stock;
    Ok(Answer::readings(&[("stock solution", concentrate, "mL"), ("diluent", volume - concentrate, "mL"), ("stock concentration", stock * 100.0, "%"), ("target concentration", target * 100.0, "%")], "C₁V₁ = C₂V₂ for compatible concentration units")?
        .caution("Follow the product label for compatibility, application and contact time. Never mix bleach with ammonia, acids or other cleaners. This arithmetic does not establish a drinking-water treatment dose."))
}

fn percent(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    match a {
        ["concentration", p] => Ok(Answer::measure(fraction(f, p)? * 1000.0, "mg/mL", "weight/volume percent means grams per 100 mL")?
            .caution("Confirm that the label specifies weight per volume. Verify the concentration and units with a clinician or pharmacist before dosing.")),
        [p, mass] => Ok(Answer::measure(fraction(f, p)? * f.n(mass, "g")?, "g", "added mass = fraction × stated basis mass")?
            .caution("Use the mass basis specified by the tested recipe. For fermenting, keep the tested salt concentration.")),
        _ => Err(ARGS.into()),
    }
}
