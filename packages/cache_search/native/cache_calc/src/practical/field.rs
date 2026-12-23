use super::*;
use cache_tool::rf::EARTH_RADIUS_M;
use std::f64::consts::PI;

pub(super) const FUNCTIONS: &[Function] = &[
    ("firewood", "firewood(species, volume in cords)", firewood),
    ("cords", "cords(species, required seasonal energy, stove efficiency)", cords),
    ("heatloss", "heatloss(surface, area, temperature difference in delta °F, R-value) or heatloss(air, volume, temperature difference in delta °F, air changes per hour)", heatloss),
    ("insulation", "insulation(material, thickness)", insulation),
    ("burn_time", "burn_time(fuel, fuel amount, input power) or burn_time(generator, fuel, fuel amount, output power, efficiency)", burn_time),
    ("propane_left", "propane_left(scale mass, cylinder tare mass)", propane_left),
    ("snowload", "snowload(snow depth, measured density or fresh|ice) or snowload(snow depth, water equivalent depth, area)", snowload),
    ("inverter", "inverter(running power, additional surge, battery voltage, efficiency)", inverter),
    ("battery", "battery(usable|runtime|charge, nameplate Ah, voltage or current, depth or efficiency[, efficiency, load])", battery),
    ("solar", "solar(panel, daily Wh, sun hours, efficiency), solar(controller, array watts, battery voltage[, margin]), solar(tilt, latitude degrees, annual|summer|winter)", solar),
    ("hydro", "hydro(net head, US gallons per minute)", hydro),
    ("wind_power", "wind_power(rotor diameter, wind speed, capacity coefficient)", wind_power),
    ("tire", "tire(cold gauge pressure, initial temperature, final temperature)", tire),
    ("recovery", "recovery(rating, vehicle GVWR) or recovery(pull, vehicle weight force, slope angle, surface factor)", recovery),
    ("stopping", "stopping(speed, reaction time, friction coefficient)", stopping),
    ("pace", "pace(paces, reference paces, reference distance)", pace),
    ("offcourse", "offcourse(path length, angular error)", offcourse),
    ("map_scale", "map_scale(map distance, scale denominator)", map_scale),
    ("optical", "optical(first height[, second height])", optical),
    ("angle_height", "angle_height(horizontal distance, angle, observer height)", angle_height),
    ("slope", "slope(rise, horizontal run)", slope),
    ("twelfths", "twelfths(tidal range, hours after low tide as a number)", twelfths),
    ("rope", "rope(breaking strength, general, unknotted|knotted)", rope),
    ("sling", "sling(total weight force, included angle)", sling),
    ("pulley", "pulley(load force, ideal advantage, total efficiency)", pulley),
    ("concrete", "concrete(length, width, thickness, bag weight)", concrete),
    ("boardfeet", "boardfeet(thickness, width, length)", boardfeet),
    ("rafter", "rafter(run, rise per 12 units of run)", rafter),
    ("sandbags", "sandbags(length, levee height)", sandbags),
    ("ice", "ice(loaded weight, clear|white, travel|stationary[, person|snowmobile|vehicle|three_quarter_ton_4x4])", ice),
    ("material_weight", "material_weight(volume, density or water|concrete|lightweight_concrete|green_red_oak) or material_weight(log, diameter, length, density or kind)", material_weight),
];

// https://www.cdc.gov/carbon-monoxide/about/
const CO: &str = "Use a working CO alarm and manufacturer-approved venting. Run generators outdoors more than 20 ft from windows, doors and vents. Keep charcoal outdoors. If symptoms occur, get to fresh air immediately and call emergency services.";
const LOAD: &str = "This estimate is not a rating. Use rated gear within the manufacturer's limits and keep people clear. Wear, water, bends and dynamic loading can reduce the margin. Use qualified rigging for loads over people or life safety.";

// https://extension.usu.edu/forestry/resources/forest-products/wood-heating
const WOOD: &[(&str, f64)] = &[
    ("alder", 17.5), ("apple", 27.0), ("green ash", 20.0), ("white ash", 24.2),
    ("aspen", 18.2), ("basswood", 13.8), ("beech", 27.5), ("birch", 20.8),
    ("boxelder", 18.3), ("horse chestnut", 13.8), ("catalpa", 16.4),
    ("cherry", 20.4), ("chestnut", 18.0), ("kentucky coffeetree", 21.6),
    ("cottonwood", 15.8), ("douglas-fir", 20.7), ("american elm", 20.0),
    ("siberian elm", 20.9), ("white fir", 14.6), ("hackberry", 21.2),
    ("hemlock", 19.3), ("honeylocust", 26.7), ("rocky mountain juniper", 21.8),
    ("larch", 21.8), ("black locust", 27.9), ("silver maple", 19.0), ("mulberry", 25.8),
    ("bur oak", 26.2), ("gambel oak", 30.7), ("red oak", 24.6), ("white oak", 29.1),
    ("oak", 24.6), // Lowest species-specific oak value in the source.
    ("osage orange", 32.9), ("lodgepole", 21.1), ("lodgepole pine", 21.1),
    ("ponderosa pine", 16.2), ("white pine", 15.9), ("pinyon", 27.1),
    ("eastern redcedar", 13.0), ("western redcedar", 18.2), ("spruce", 15.5),
    ("engelmann spruce", 15.0), ("sycamore", 19.5), ("black walnut", 22.2), ("willow", 17.6),
];

fn firewood(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [wood, volume] = a else { return Err(ARGS.into()) };
    let cords = f.n(volume, "ft^3")? / 128.0;
    Answer::measure(cords * table(WOOD, wood)? * 1e6, "BTU", "approximate USU BTU per stacked cord × cords")
}

fn cords(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [wood, heat, efficiency] = a else { return Err(ARGS.into()) };
    Answer::measure(f.n(heat, "BTU")? / (1e6 * table(WOOD, wood)? * positive(fraction(f, efficiency)?, "stove efficiency")?), "cords",
        "seasonal heat / (approximate BTU per cord × stove efficiency)")
}

fn heatloss(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    match a {
        ["surface", area, temperature, r] => {
            let dt = f.n(temperature, "deltaF")?;
            Answer::measure(f.p(area, "ft^2")? * dt / positive(f.scalar(r)?, "imperial R-value")?,
                "BTU/h", "surface heat loss = ft² × temperature difference in °F / imperial R-value")
        }
        ["air", volume, temperature, changes] => {
            Answer::measure(0.018 * f.p(volume, "ft^3")? * f.n(temperature, "deltaF")? * nonnegative(f.scalar(changes)?, "air changes per hour")?,
                "BTU/h", "infiltration estimate = 0.018 × ft³ × air changes per hour × temperature difference in °F")
        }
        _ => Err(ARGS.into()),
    }
}

fn insulation(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://basc.pnnl.gov/information/typical-r-values-and-vapor-retarder-classifications-common-insulation-materials
    // https://basc.pnnl.gov/redcalc/tool/loose-fill-insulation
    let [material, thickness] = a else { return Err(ARGS.into()) };
    let per_inch = table(&[("fiberglass batt", 2.5), ("loose fiberglass", 2.2), ("cellulose", 3.2),
        ("mineral wool", 3.0), ("EPS", 3.8), ("XPS", 5.0), ("polyiso", 6.0)], material)?;
    Answer::measure(f.n(thickness, "inch")? * per_inch, "ft²·h·°F/BTU", "thickness × low typical insulation R-value per inch")
}

fn burn_time(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.eia.gov/energyexplained/units-and-calculators/british-thermal-units.php
    // https://www.eia.gov/energyexplained/units-and-calculators/energy-conversion-calculators.php
    // https://afdc.energy.gov/files/u/publication/autogas_fueltanks_lines.pdf#page=22
    // https://nj-vegetable-crops-online-resources.rutgers.edu/wp-content/uploads/2015/06/2011-NJ-Ag-Convention-and-Trade-Show-Proceedings.pdf#page=22
    // https://www.umass.edu/agriculture-food-environment/greenhouse-floriculture/greenhouse-best-management-practices-bmp-manual/energy
    let (fuel, amount, power, efficiency) = match a {
        [fuel, amount, power] => (*fuel, *amount, *power, 1.0),
        ["generator", fuel, amount, power, efficiency] => (*fuel, *amount, *power, positive(fraction(f, efficiency)?, "generator efficiency")?),
        _ => return Err(ARGS.into()),
    };
    let (unit, energy) = table(&[("propane", ("gal", 91452.0)), ("propane_mass", ("lb", 21548.0)),
        ("gasoline", ("gal", 120166.0)), ("diesel", ("gal", 137381.0)), ("heating_oil", ("gal", 138500.0)),
        ("natural_gas", ("ft^3", 1030.0)), ("electric", ("kWh", 3412.0)),
        ("kerosene", ("gal", 134000.0)), ("pellets", ("lb", 8000.0))], fuel)?;
    let btu = f.n(amount, unit)? * energy;
    Ok(Answer::readings(&[("fuel energy", btu, "BTU"), ("estimated runtime", btu * efficiency / f.p(power, "BTU/h")?, "h")],
        "fuel amount × energy per unit × efficiency / appliance power")?.caution(CO))
}

fn propane_left(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [gross, tare] = a else { return Err(ARGS.into()) };
    Answer::measure(nonnegative(f.p(gross, "lb")? - f.p(tare, "lb")?, "fuel mass")?, "lb", "propane mass = gross weight minus stamped tare")
}

fn snowload(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.fema.gov/sites/default/files/documents/fema957_snowload_guide.pdf#page=15
    let answer = match a {
        [depth, "fresh"] => {
            let ft = f.n(depth, "ft")?;
            Answer::readings(&[("lighter fresh snow", ft * 3.0, "lb/ft²"), ("wet fresh snow", ft * 21.0, "lb/ft²")],
                "depth × FEMA fresh-snow range; use the upper estimate for conservative planning")?
        }
        [depth, "ice"] => Answer::measure(f.n(depth, "inch")? * 5.0, "lb/ft²", "FEMA rounded-up ice weight per inch × depth")?,
        [depth, density] => Answer::measure(f.n(depth, "ft")? * f.p(density, "lb/ft^3")?, "lb/ft²", "load per area = depth × measured or specified snow density")?,
        [snow, water, area] => {
            f.n(snow, "ft")?;
            let psf = 62.4 * f.n(water, "ft")?;
            Answer::readings(&[("load per area", psf, "lb/ft²"), ("total area load", psf * f.p(area, "ft^2")?, "lb")],
                "snow water equivalent depth × freshwater unit weight, multiplied by area for total load")?
        }
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution("A load estimate cannot certify a roof. Sagging, cracking sounds or stuck doors can signal structural distress. Stay clear and contact a qualified professional."))
}

fn inverter(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://samlexamerica.com/resources-support/faq/inverters-general-information/
    let [running, surge, volts, efficiency] = a else { return Err(ARGS.into()) };
    let running = f.p(running, "W")?;
    let surge = f.n(surge, "W")?;
    let input = f.p(volts, "V")? * positive(fraction(f, efficiency)?, "efficiency")?;
    Ok(Answer::readings(&[("continuous planning size", running * 1.25, "W"), ("starting load", running + surge, "W"),
        ("running DC current", running / input, "A")], "25% planning headroom plus separately checked starting surge and approximate DC load")?
        .caution("Use manufacturer surge-duration and VA ratings. Protect DC wiring at the battery. Disconnect mains and verify dead before work. Capacitors can retain charge."))
}

fn battery(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let answer = match a {
        ["usable", ah, volts, depth, efficiency] | ["runtime", ah, volts, depth, efficiency, ..] => {
            let energy = f.p(ah, "Ah")? * f.p(volts, "V")? * fraction(f, depth)? * fraction(f, efficiency)?;
            match a {
                ["usable", ..] => Answer::measure(energy, "Wh", "usable Wh = Ah × V × allowable depth of discharge × efficiency")?,
                ["runtime", _, _, _, _, load] => Answer::measure(energy / f.p(load, "W")?, "h", "runtime = usable Wh / load W")?,
                _ => return Err(ARGS.into()),
            }
        }
        ["charge", ah, current, efficiency] => Answer::measure(f.p(ah, "Ah")? / (f.p(current, "A")? * positive(fraction(f, efficiency)?, "efficiency")?), "h",
            "charge time estimate = replaced amp-hours / (charge current × efficiency)")?,
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution("Use manufacturer limits and a suitable charger. Batteries can overheat or cause fire. Protect wiring at the source and use matched cells and a protection system for lithium packs."))
}

fn solar(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.renogy.com/blogs/buyers-guide/solar-charge-controller-sizing-and-how-to-choose-one
    // https://www.renogy.com/blogs/user-story/do-you-need-a-solar-charge-controller-for-rv
    match a {
        ["panel", load, sun, efficiency] => Answer::measure(f.p(load, "Wh")? / (f.p(sun, "h")? * positive(fraction(f, efficiency)?, "efficiency")?), "W",
            "panel watts = daily load Wh / equivalent full-sun hours / system efficiency"),
        ["controller", watts, volts, tail @ ..] => {
            let current = f.p(watts, "W")? / f.p(volts, "V")?;
            let margin = match tail { [] => 1.25, [margin] => f.scalar(margin)?, _ => return Err(ARGS.into()) };
            if margin < 1.0 { return Err("design multiplier must be at least one".into()); }
            Ok(Answer::measure(current * margin, "A", "MPPT battery-side output rating estimate = array watts / battery volts × margin (default 1.25)")?
                .caution("Check PV input current separately against the manufacturer's input and short-circuit current limits. Also check worst-case cold array open-circuit voltage, manufacturer sizing instructions, local code, conductor ampacity and source protection."))
        }
        ["tilt", lat, season] => {
            // https://www.nrel.gov/docs/fy00osti/27943.pdf#page=41
            let lat = f.scalar(lat)?.abs();
            if lat > 90.0 { return Err("latitude must be within 90 degrees".into()); }
            let offset = table(&[("annual", 0.0), ("summer", -15.0), ("winter", 15.0)], season)?;
            Answer::measure((lat + offset).clamp(0.0, 90.0), "°", "equator-facing starting tilt = absolute latitude plus seasonal offset")
        }
        _ => Err(ARGS.into()),
    }
}

fn hydro(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.energy.gov/energysaver/planning-microhydropower-system
    let [head, flow] = a else { return Err(ARGS.into()) };
    Answer::measure(f.p(head, "ft")? * f.p(flow, "gal/min")? / 10.0, "W", "rough micro-hydro output = net head in ft × flow in US gpm / 10")
}

fn wind_power(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [diameter, speed, coefficient] = a else { return Err(ARGS.into()) };
    let cp = fraction(f, coefficient)?;
    if cp > 16.0 / 27.0 { return Err("coefficient exceeds the Betz limit".into()); }
    Answer::measure(0.5 * 1.225 * PI * (f.p(diameter, "m")? / 2.0).powi(2) * f.n(speed, "m/s")?.powi(3) * cp,
        "W", "rotor power estimate = ½ × standard sea-level air density × swept area × wind speed³ × coefficient")
}

fn tire(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [pressure, initial, final_temp] = a else { return Err(ARGS.into()) };
    let initial = f.p(initial, "K")?;
    let final_temp = f.p(final_temp, "K")?;
    let psi = (f.n(pressure, "psi")? + 14.6959) * final_temp / initial - 14.6959;
    Ok(Answer::measure(psi.max(0.0), "psi", "ideal-gas estimate at fixed tire volume using absolute pressure and temperature")?
        .caution("Set cold tire pressure from the vehicle placard and check it with a gauge."))
}

fn recovery(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.warn.com/pages/basic-guide-to-winching
    let answer = match a {
        ["rating", mass] => Answer::measure(f.p(mass, "lb")? * 1.5, "lbf", "Warn minimum planning capacity = 1.5 × vehicle gross weight rating")?,
        ["pull", weight, angle, factor] => {
            let angle = f.quantity(angle, "°")?;
            if !(0.0..90.0).contains(&angle) { return Err("use an uphill slope under 90 degrees".into()); }
            let weight = f.p(weight, "lbf")?;
            Answer::measure(weight * (nonnegative(f.scalar(factor)?, "surface factor")? + angle.to_radians().sin()), "lbf",
                "static estimate = weight force × (supplied surface factor + sin slope)")?
        }
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution(LOAD))
}

fn stopping(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [speed, reaction, friction] = a else { return Err(ARGS.into()) };
    let v = f.n(speed, "m/s")?;
    let distance = v * f.n(reaction, "s")? + v * v / (2.0 * 9.80665 * positive(f.scalar(friction)?, "friction coefficient")?);
    Ok(Answer::measure(distance, "m", "ideal level-road stopping distance = speed × reaction time + speed² / (2 × g × supplied friction)")?
        .caution("Actual stopping distance varies with surface, grade, tires and brakes. Leave extra space and adjust speed to conditions."))
}

fn pace(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [steps, reference, distance] = a else { return Err(ARGS.into()) };
    Answer::measure(nonnegative(f.scalar(steps)?, "paces")? / count(f, reference)? * f.p(distance, "m")?, "m",
        "distance = counted paces / reference paces × reference distance")
}

fn offcourse(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [distance, angle] = a else { return Err(ARGS.into()) };
    let angle = f.quantity(angle, "°")?;
    if angle.abs() > 180.0 { return Err("error angle must be within 180 degrees".into()); }
    Answer::measure(f.n(distance, "m")? * angle.to_radians().sin().abs(), "m", "cross-track offset on a short path = distance × |sin bearing error|")
}

fn map_scale(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [distance, scale] = a else { return Err(ARGS.into()) };
    let scale = scale.strip_prefix("1:").unwrap_or(scale);
    Answer::measure(f.n(distance, "m")? * count(f, scale)?, "m", "ground distance = map distance × scale denominator")
}

fn optical(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let (first, second) = match a {
        [one] => (f.n(one, "m")?, 0.0),
        [one, two] => (f.n(one, "m")?, f.n(two, "m")?),
        _ => return Err(ARGS.into()),
    };
    Answer::measure((2.0 * EARTH_RADIUS_M).sqrt() * (first.sqrt() + second.sqrt()) / 1000.0, "km",
        "approximate geometric horizon = √(2Rh₁) + √(2Rh₂)")
}

fn angle_height(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [distance, angle, eye] = a else { return Err(ARGS.into()) };
    let angle = f.quantity(angle, "°")?;
    if angle.abs() >= 90.0 { return Err("angle must be between −90 and 90 degrees".into()); }
    Answer::measure(f.n(eye, "m")? + f.p(distance, "m")? * angle.to_radians().tan(), "m", "height = eye height + horizontal distance × tan(angle)")
}

fn slope(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [rise, run] = a else { return Err(ARGS.into()) };
    let grade = f.quantity(rise, "m")? / f.p(run, "m")?;
    Answer::readings(&[("grade", 100.0 * grade, "%"), ("angle", grade.atan().to_degrees(), "°")], "grade = rise / horizontal run, angle = arctan(grade)")
}

fn twelfths(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [range, hours] = a else { return Err(ARGS.into()) };
    let hours = f.scalar(hours)?;
    if !(0.0..=6.0).contains(&hours) { return Err("rule of twelfths covers zero through six equal tide intervals".into()); }
    let weights = [1.0, 2.0, 3.0, 3.0, 2.0, 1.0];
    let slot = hours.floor() as usize;
    let parts = weights[..slot].iter().sum::<f64>() + weights.get(slot).copied().unwrap_or(0.0) * hours.fract();
    Ok(Answer::measure(f.n(range, "m")? * parts / 12.0, "m", "rough rule of twelfths: 1, 2, 3, 3, 2, 1 parts across six intervals")?
        .caution("Use official local tide predictions and observations for safety-critical decisions."))
}

fn rope(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.cmcpro.com/itrs-2025-presentation-testing-old-and-unused-rope/
    // https://www.osha.gov/sites/default/files/2021-04/Advanced%20Rigging%20Principles%20-%20Instructor%20Workbook.pdf#page=61
    let [rating, use_case, knot] = a else { return Err(ARGS.into()) };
    if use_case.eq_ignore_ascii_case("people") {
        return Err("Use equipment rated for the intended use. Breaking strength alone cannot establish a personnel or fall-protection rating.".into());
    }
    if !use_case.eq_ignore_ascii_case("general") { return Err(ARGS.into()); }
    let efficiency = table(&[("unknotted", 1.0), ("knotted", 0.5)], knot)?;
    Ok(Answer::measure(f.p(rating, "lbf")? * efficiency / 10.0, "lbf", "general load estimate = breaking strength × knot allowance / 10")?.caution(LOAD))
}

fn sling(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [load, angle] = a else { return Err(ARGS.into()) };
    let deg = f.n(angle, "°")?;
    if deg >= 180.0 { return Err("included angle must be under 180 degrees".into()); }
    Ok(Answer::measure(f.p(load, "lbf")? / (2.0 * (deg.to_radians() / 2.0).cos()), "lbf per leg",
        "each leg of a symmetric loaded sling carries total force / (2 × cos(included angle / 2))")?.caution(LOAD))
}

fn pulley(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [load, advantage, efficiency] = a else { return Err(ARGS.into()) };
    let pull = f.p(load, "lbf")? / (count(f, advantage)? * positive(fraction(f, efficiency)?, "overall efficiency")?);
    Ok(Answer::measure(pull, "lbf", "pulling force = load force / (ideal mechanical advantage × overall efficiency)")?.caution(LOAD))
}

fn concrete(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.quikrete.com/construction-products-guide/-/assets/files/data_sheet-concrete%20mix%201101.pdf
    let [length, width, thickness, bag] = a else { return Err(ARGS.into()) };
    let size = f.p(bag, "lb")?;
    let yield_ft3 = [(40.0_f64, 0.30), (50.0, 0.375), (60.0, 0.45), (80.0, 0.60), (90.0, 0.675)]
        .into_iter().find(|(lb, _)| (size - lb).abs() < 0.001).map(|(_, ft3)| ft3).ok_or("unknown bag size")?;
    let volume = f.p(length, "ft")? * f.p(width, "ft")? * f.p(thickness, "ft")?;
    Answer::readings(&[("volume", volume, "ft³"), ("whole bags", (volume / yield_ft3).ceil(), "")],
        "rectangular volume / Quikrete 1101 bag yield, rounded up")
}

fn boardfeet(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [thickness, width, length] = a else { return Err(ARGS.into()) };
    Answer::measure(f.p(thickness, "inch")? * f.p(width, "inch")? * f.p(length, "ft")? / 12.0,
        "board feet", "board feet = thickness in inches × width in inches × length in feet / 12")
}

fn rafter(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [run, rise] = a else { return Err(ARGS.into()) };
    Answer::measure(f.p(run, "ft")? * (1.0 + (nonnegative(f.scalar(rise)?, "rise per 12")? / 12.0).powi(2)).sqrt(),
        "ft", "rafter length before tails and cuts = run × √(1 + (rise/12)²)")
}

fn sandbags(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://extension.usu.edu/post-wildfire/files/USACE-Sandbag-Pamphlet.pdf#page=5
    // https://www.yellowstonecountymt.gov/des/sandbags.asp
    let [length, height] = a else { return Err(ARGS.into()) };
    let ft = f.p(height, "ft")?;
    if ft > 4.0 { return Err("USACE pyramid table ends at 4 ft".into()); }
    let per_100 = [800.0, 2100.0, 4500.0, 7800.0][ft.ceil() as usize - 1];
    Ok(Answer::measure((per_100 * f.p(length, "ft")? / 100.0).ceil(), "bags", "conservative public-works pyramid sandbag count per 100 ft using the next listed height")?
        .caution("Follow local flood and evacuation instructions. Sandbags cannot guarantee flood protection."))
}

fn ice(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.dnr.state.mn.us/safety/ice/ice-thickness-guidelines-weight.html
    // https://www.dnr.state.mn.us/safety/ice/thickness.html
    // https://www.dnr.state.mn.us/safety/ice/check-ice-thickness.html
    let [load, kind, use_case, category @ ..] = a else { return Err(ARGS.into()) };
    let factor = table(&[("clear", 1.0), ("white", 2.0)], kind)?;
    let lb = f.p(load, "lb")?;
    let (minimum, formula, caution) = match (*use_case, category) {
        ("travel", []) if lb <= 20_000.0 => (
            (lb / 50.0).sqrt().ceil().max(4.0) * factor,
            "Minnesota DNR travel weight table for new clear ice, doubled for white ice",
            "Ice is never fully safe. Include people, vehicle and gear in the loaded weight. Check thickness as you go and follow local closures and advice.",
        ),
        ("travel", []) => return Err("loaded weight exceeds the travel table's 20,000 lb limit".into()),
        ("stationary", _) if factor != 1.0 => return Err("the stationary table applies only to new, clear ice".into()),
        ("stationary", category) => {
            let thickness = match category {
                ["person"] if lb <= 800.0 => 6.0,
                ["snowmobile"] if lb < 1100.0 => 10.0,
                [] | ["vehicle"] if (1100.0..2200.0).contains(&lb) => 13.0,
                [] | ["vehicle"] if (2200.0..4400.0).contains(&lb) => 16.0,
                [] | ["vehicle"] if (4400.0..6600.0).contains(&lb) => 18.0,
                ["three_quarter_ton_4x4"] if lb <= 11_000.0 => 22.0,
                _ => return Err("load is outside the applicable stationary table; select person, snowmobile, vehicle or three_quarter_ton_4x4".into()),
            };
            (thickness, "Minnesota DNR stationary load table for more than 2 hours and less than 7 days",
             "Ice is never fully safe. Use the total loaded weight including people and gear, and check new, clear ice at the site. This table covers more than 2 hours and less than 7 days. Follow local closures and advice.")
        }
        _ => return Err(ARGS.into()),
    };
    Ok(Answer::measure(minimum, "in", formula)?.caution(caution))
}

fn material_weight(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.fhwa.dot.gov/bridge/pubs/nhi15044.pdf#page=272
    // https://research.fs.usda.gov/download/treesearch/5914.pdf#page=4
    // https://research.fs.usda.gov/silvics/southern-red-oak
    let (volume, density) = match a {
        [volume, density] => (f.n(volume, "m^3")?, *density),
        ["log", diameter, length, density] => (PI * (f.p(diameter, "m")? / 2.0).powi(2) * f.p(length, "m")?, *density),
        _ => return Err(ARGS.into()),
    };
    let density = table(&[("water", 62.4), ("concrete", 150.0), ("lightweight_concrete", 125.0),
        ("green_red_oak", 66.0)], density).map(|pcf| pcf * 0.453_592_37 / 0.3048_f64.powi(3))
        .or_else(|_| f.p(density, "kg/m^3"))?;
    Ok(Answer::measure(volume * density, "kg", "material mass = volume × density; log volume assumes a cylinder")?
        .caution("Actual density varies with moisture, compaction and composition. Weigh the load before a capacity-critical lift or haul."))
}
