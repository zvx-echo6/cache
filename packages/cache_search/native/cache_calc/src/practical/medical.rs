use super::*;
use crate::dates;

pub(super) const FUNCTIONS: &[Function] = &[
    ("dose", "dose(weight, prescribed mg/kg, label mg/mL[, prescribed maximum mg])", dose),
    ("concentration", "concentration(percent, weight/volume percent) or concentration(ratio, ratio such as 1:1000)", concentration),
    ("drip", "drip(prescribed volume, infusion time, actual drop factor from the IV set label in gtt/mL)", drip),
    ("burn_area", "burn_area(adult, body region[, region ...]) or burn_area(palmar, handprint count)", burn_area),
    ("parkland", "parkland(adult|classic, weighable body mass, burn surface percent)", parkland),
    ("child_weight", "child_weight(age in whole years)", child_weight),
    ("maintenance", "maintenance(child weight)", maintenance),
    ("ors", "ors(recipe) or ors(plan_b, patient weight)", ors),
    ("oxygen", "oxygen(D|E|M|H|K, gauge pressure, prescribed flow)", oxygen),
    ("pregnancy_due", "pregnancy_due(first day of last menstrual period)", pregnancy_due),
    ("ascent", "ascent(starting sleeping altitude, target sleeping altitude)", ascent),
    ("fallout", "fallout(rate at hour one in R/h, time after event)", fallout),
    ("fallout_dose", "fallout_dose(rate at hour one in R/h, entry time, exit time)", fallout_dose),
    ("fallout_time", "fallout_time(rate at hour one in R/h, entry time, exposure budget in R)", fallout_time),
    ("shelter_pf", "shelter_pf(inside, outside R/h, protection factor) or shelter_pf(material, earth|concrete, thickness)", shelter_pf),
    ("radiation", "radiation(rem, dose in Sv) or radiation(rad, absorbed dose in Gy)", radiation),
];

const DOSE: &str = "Arithmetic estimate from the supplied instructions. Check the label, dosing interval and prescribed maximum with a clinician or pharmacist before administering. Get medical help when possible.";
const MEDICAL: &str = "Clinical estimate. Get medical help and confirm the inputs, patient-specific limits and monitoring requirements with a qualified clinician.";
const FALLOUT: &str = "Rule of thumb for fallout from one detonation with a known time. A measured reading overrides it and fallout can still be arriving. Follow official shelter or evacuation instructions.";

fn dose(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [mass, prescribed, strength, tail @ ..] = a else { return Err(ARGS.into()) };
    let mg = f.p(mass, "kg")? * f.p(prescribed, "mg/kg")?;
    let concentration = f.p(strength, "mg/mL")?;
    let answer = match tail {
        [] => Answer::readings(&[("label concentration", concentration, "mg/mL"), ("calculated dose", mg, "mg"), ("volume", mg / concentration, "mL")], "weight × prescribed mg/kg, then dose / label concentration")?,
        [max] => {
            let max = f.p(max, "mg")?;
            let capped = mg.min(max);
            Answer::readings(&[("label concentration", concentration, "mg/mL"), ("calculated dose before cap", mg, "mg"),
                ("supplied dose maximum", max, "mg"), ("dose after cap", capped, "mg"), ("volume", capped / concentration, "mL")],
                "min(weight × prescribed mg/kg, supplied dose maximum), then dose / label concentration")?
        }
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution(DOSE))
}

fn concentration(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [kind, text] = a else { return Err(ARGS.into()) };
    let mg_ml = match *kind {
        "percent" => 1000.0 * fraction(f, text)?,
        "ratio" => {
            let d = text.strip_prefix("1:").ok_or("a weight/volume ratio must start with 1:")?;
            1000.0 / positive(f.scalar(d)?, "ratio volume")?
        }
        _ => return Err(ARGS.into()),
    };
    Ok(Answer::measure(mg_ml, "mg/mL", "grams in a stated volume × 1,000 mg/g divided by mL")?.caution(DOSE))
}

fn drip(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.ncbi.nlm.nih.gov/books/NBK593207/
    let [volume, duration, set] = a else { return Err(ARGS.into()) };
    let rate = f.p(volume, "mL")? / f.p(duration, "min")?;
    let factor = set.strip_suffix("gtt/mL").unwrap_or(set).trim().parse::<u32>()
        .ok().filter(|factor| *factor > 0).ok_or("supply the whole-number factor from the IV set label")?;
    Ok(Answer::readings(&[("volume rate", rate * 60.0, "mL/h"), ("actual IV set factor supplied", f64::from(factor), "gtt/mL"),
        ("estimated drip rate", rate * f64::from(factor), "drops/min")], "drops/min = volume in mL × tubing drops/mL / prescribed minutes")?
        .caution("Use the actual drop factor from the IV set label and confirm the volume, time and rate with a clinician before use. Tubing sets have different factors."))
}

fn burn_area(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.ameriburn.org/burn-care-team/resources/guidelines-for-burn-patient-referral
    let values = &[("head", 9.0), ("left_arm", 9.0), ("right_arm", 9.0), ("front_trunk", 18.0), ("back_trunk", 18.0),
        ("left_leg", 18.0), ("right_leg", 18.0), ("perineum", 1.0)];
    let (area, formula) = match a {
        ["adult", regions @ ..] if !regions.is_empty() => {
            let mut area = 0.0;
            for (i, region) in regions.iter().enumerate() {
                if regions[..i].iter().any(|r| r.eq_ignore_ascii_case(region)) { return Err("count each region once".into()); }
                area += table(values, region)?;
            }
            (area, "adult Rule of Nines for total burned surface area")
        }
        ["palmar", hands] => {
            let x = positive(f.scalar(hands)?, "patient handprint equivalents")?;
            if x > 15.0 { return Err("palmar estimate is for small burns".into()); }
            (x, "patient's whole palmar handprint including fingers ≈ 1% TBSA")
        }
        _ => return Err(ARGS.into()),
    };
    Ok(Answer::measure(area, "%", formula)?
        .caution("Count partial-thickness or deeper burns. Use an age-specific chart for large burns in children and seek medical assessment."))
}

fn parkland(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // ABA 2024 clinical guideline initiates adult resuscitation at 2 mL/kg per % TBSA.
    // https://pubmed.ncbi.nlm.nih.gov/38051821/
    let [kind, weight, area] = a else { return Err(ARGS.into()) };
    let (factor, formula) = match *kind {
        "adult" => (2.0, "ABA adult initial estimate: 2 mL × kg × percent TBSA"),
        "classic" => (4.0, "classic Parkland estimate: 4 mL × kg × percent TBSA"),
        _ => return Err(ARGS.into()),
    };
    let percent = 100.0 * fraction(f, area)?;
    if percent < 20.0 { return Err("this adult estimate applies to burns of at least 20% TBSA".into()); }
    let volume = factor * f.p(weight, "kg")? * percent;
    Ok(Answer::readings(&[("initial 24-hour volume", volume, "mL"), ("first eight hours", volume / 16.0, "mL/h"),
        ("next sixteen hours", volume / 32.0, "mL/h")], formula)?
        .caution("Urgent specialist treatment and evacuation are needed. The clock starts at the burn. A clinician selects the fluid protocol and adjusts to urine output and other findings."))
}

fn child_weight(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://iris.who.int/bitstream/handle/10665/331599/9789240002869-eng.pdf#page=22
    let [age] = a else { return Err(ARGS.into()) };
    let age = count(f, age)?;
    if age > 10.0 { return Err("estimate applies to ages 1–10 years".into()); }
    Ok(Answer::measure(2.0 * (age + 4.0), "kg", "WHO guide's approximate child weight = 2 × (age in years + 4)")?
        .caution("Use a measured weight when possible. This rough estimate is unsuitable as the sole basis for administering medication."))
}

fn maintenance(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.royaldevon.nhs.uk/media/ug4bhnnx/paediatric-intravenous-fluid-prescription-and-the-management-of-hyponatraemia-and-hypernatraemia_redacted.pdf
    let [mass] = a else { return Err(ARGS.into()) };
    let kg = f.p(mass, "kg")?;
    let rate = 4.0 * kg.min(10.0) + 2.0 * (kg - 10.0).clamp(0.0, 10.0) + (kg - 20.0).max(0.0);
    Ok(Answer::measure(rate, "mL/h", "hourly 4–2–1 baseline: 4 for first 10 kg, 2 for next 10 kg, 1 above 20 kg")?.caution(MEDICAL))
}

fn ors(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.unicef.org/zimbabwe/media/1261/file/Protecting%20Ourselves%20From%20Cholera%20%28Cholera%20Flip%20Chart%29%20.pdf#page=35
    // https://iris.who.int/bitstream/handle/10665/331599/9789240002869-eng.pdf#page=22
    match a {
        ["recipe"] => Ok(Answer::readings(&[("safe water", 1.0, "L"), ("sugar", 6.0, "level tsp"), ("salt", 0.5, "level tsp")], "UNICEF emergency sugar-and-salt solution")?
            .caution("Use a commercial ORS packet when available and follow its label. Measure level teaspoons exactly. Give frequent small sips and seek medical care for dehydration.")),
        ["plan_b", mass] => Ok(Answer::readings(&[("prepared oral rehydration solution", f.p(mass, "kg")? * 75.0, "mL"), ("initial period", 4.0, "h")], "WHO Plan B approximate first four hours for some dehydration: 75 mL/kg")?
            .caution("Use standard prepared ORS, give frequent small sips and reassess with a clinician. Severe dehydration or inability to drink needs urgent care.")),
        _ => Err(ARGS.into()),
    }
}

fn oxygen(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://ems.tamu.edu/wp-content/uploads/2021/01/SDO-2021_signed.pdf#page=449
    let [kind, pressure, flow] = a else { return Err(ARGS.into()) };
    let factor = table(&[("d", 0.16), ("e", 0.28), ("m", 1.56), ("h", 3.15), ("k", 3.15)], kind)?;
    let pressure = (f.n(pressure, "psi")? - 200.0).max(0.0);
    let time = (pressure * factor / f.p(flow, "L/min")? + 1e-10).floor();
    Ok(Answer::readings(&[("estimated time before reserve", time, "min"), ("gauge reserve", 200.0, "psi")], "floor((gauge psi − 200 psi reserve) × cylinder factor / prescribed flow)")?
        .caution("Confirm the cylinder factor and gauge, arrange adequate backup oxygen and continue the prescribed flow."))
}

fn pregnancy_due(a: &[&str], _: &mut Evaluator<'_>, now: &str) -> Calc {
    let [start] = a else { return Err(ARGS.into()) };
    let start = dates::day(start, now).ok_or(ARGS)?;
    let due = dates::day_name(start + 280).ok_or(ARGS)?;
    let elapsed = dates::day("today", now).ok_or(ARGS)? - start;
    if elapsed < 0 { return Err("the last menstrual period begins after today".into()); }
    Ok(Answer::text(format!("Estimated due date {due}\nElapsed {} weeks and {} days", elapsed / 7, elapsed % 7),
        "estimated due date = first day of last menstrual period + 280 days")?
        .caution("Confirm pregnancy dating with a prenatal clinician."))
}

fn ascent(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.cdc.gov/yellow-book/hcp/environmental-hazards-risks/high-altitude-travel-and-altitude-illness.html
    let [start, end] = a else { return Err(ARGS.into()) };
    let start = f.quantity(start, "m")?;
    let end = f.quantity(end, "m")?;
    let gain = (end - start.max(3000.0)).max(0.0);
    let mut readings = Vec::new();
    let caution = if start <= 1200.0 && end >= 2750.0 {
        readings.push(("staging nights before higher ascent", 3.0, ""));
        "Avoid a direct ascent from low altitude to a sleeping altitude of 2,750 m or higher. Stage for 3 nights around 2,450–2,750 m before going higher. Above 3,000 m, increase sleeping altitude by at most 500 m per night with an extra night for each 1,000 m gained. Stop ascending if symptoms appear and descend if they worsen."
    } else {
        "Acclimatize before going high. Stop ascending when altitude illness symptoms appear and descend if they worsen. The ascent estimate covers the gain above 3,000 m."
    };
    readings.extend([("minimum ascent nights for gain above 3,000 m", (gain / 500.0).ceil(), ""),
        ("additional acclimatization nights above 3,000 m", (gain / 1000.0).floor(), "")]);
    Ok(Answer::readings(&readings, "CDC staging guidance and gradual ascent above 3,000 m")?.caution(caution))
}

fn fallout_rate(rate: f64, hours: f64) -> f64 {
    rate * hours.powf(-1.2)
}

fn fallout_hour(f: &mut Evaluator<'_>, input: &str) -> Result<f64, String> {
    let hours = f.quantity(input, "h")?;
    if (1.0..=24.0 * 180.0).contains(&hours) { Ok(hours) } else { Err("fallout approximation covers hour one through roughly six months".into()) }
}

fn fallout(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.ncbi.nlm.nih.gov/books/NBK219147/
    let [rate, time] = a else { return Err(ARGS.into()) };
    let rate = f.n(rate, "roentgen/h")?;
    let hours = fallout_hour(f, time)?;
    Ok(Answer::measure(fallout_rate(rate, hours), "R/h", "empirical 7–10 approximation: rate at hour one × hours^−1.2")?.caution(FALLOUT))
}

fn fallout_dose(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [rate, start, end] = a else { return Err(ARGS.into()) };
    let rate = f.n(rate, "roentgen/h")?;
    let start = fallout_hour(f, start)?;
    let end = fallout_hour(f, end)?;
    if end < start { return Err("exit time precedes entry".into()); }
    let dose = 5.0 * rate * (start.powf(-0.2) - end.powf(-0.2));
    Ok(Answer::readings(&[("approximate exposure", dose, "R"), ("entry rate", fallout_rate(rate, start), "R/h"),
        ("exit rate", fallout_rate(rate, end), "R/h")], "integral of first-hour rate × time^−1.2 between entry and exit")?.caution(FALLOUT))
}

fn fallout_time(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [rate, start, budget] = a else { return Err(ARGS.into()) };
    let rate = f.p(rate, "roentgen/h")?;
    let start = fallout_hour(f, start)?;
    let budget = f.n(budget, "roentgen")?;
    let end = (start.powf(-0.2) - budget / (5.0 * rate)).powf(-5.0);
    if !(start..=24.0 * 180.0).contains(&end) { return Err("this input does not reach the exposure budget within the model interval".into()); }
    Ok(Answer::readings(&[("modelled interval", end - start, "h"), ("entry rate", fallout_rate(rate, start), "R/h"),
        ("exit rate", fallout_rate(rate, end), "R/h")], "solve the integrated fallout exposure model for the exit hour")?.caution(FALLOUT))
}

fn shelter_pf(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://oism.org/nwss.pdf#page=19
    let answer = match a {
        ["inside", rate, pf] => Answer::measure(f.n(rate, "roentgen/h")? / positive(f.scalar(pf)?, "protection factor")?, "R/h", "inside fallout gamma rate = outside rate / supplied shielding factor")?,
        ["material", material, thickness] => {
            let half = table(&[("earth", 3.6), ("concrete", 2.4)], material)?;
            Answer::measure(2_f64.powf(f.n(thickness, "inch")? / half), "", "idealised gamma shielding factor = 2^(thickness / material half-value thickness)")?
        }
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution("Estimate for fallout gamma only. Openings, geometry and thin roofs can dominate. Use measurements and official shelter instructions."))
}

fn radiation(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let answer = match a {
        ["rem", dose] => Answer::measure(f.n(dose, "rem")?, "rem", "fend equivalent-dose conversion: 1 Sv = 100 rem")?,
        ["rad", dose] => Answer::measure(100.0 * f.n(dose, "Gy")?, "rad", "absorbed dose: 1 Gy = 100 radiation absorbed dose units (rad)")?,
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution("Exposure in roentgens, absorbed dose in grays or rad, and equivalent dose in sieverts or rem are different quantities."))
}
