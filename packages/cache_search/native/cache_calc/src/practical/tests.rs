use super::functions;
use crate::CalculateTool;
use cache_tool::{NoSavedPlaces, Tool, ToolCtx, ToolOutput};
use serde_json::{json, Value};
use std::collections::BTreeSet;

fn calculate(expression: &str) -> Value {
    let ctx = ToolCtx {
        location: None,
        places: &NoSavedPlaces,
        now: "2026-12-22T14:35:00-07:00",
        geocoder: None,
        live_fetcher: None,
    };
    match CalculateTool.run(&ctx, &json!({ "expression": expression })) {
        Ok(ToolOutput::Json(value)) => value,
        Ok(_) => panic!("expected a structured result"),
        Err(error) => error.to_json(),
    }
}

// Values from the sources cited by each formula, or independently worked inputs.
#[test]
fn references_cover_every_named_calculation() {
    let cases = [
        ("rain(100 m^2, 10 mm, 85%)", "850 L"),
        ("tank(box, 2 m, 1 m, 3 m)", "6000 L"),
        ("tank(well, 2 m, 1 m)", "3141.59 L"),
        ("water(group, 4, 2 days)", "upper estimate = 120 L"),
        ("head(pressure, 1 m)", "1.42233 psi"),
        ("snow_water(10 L)", "10:1 estimate = 1 L"),
        ("ram_pump(20 L/min, 2 m, 10 m, 60%)", "2.4 L/min"),
        ("ram_pump(12 gal/min, 6 ft, 20 ft) to gal/min", "2.16"),
        ("boil(0 m)", "rolling boil for disinfection = 1 min"),
        ("boil(2500 m)", "rolling boil for disinfection = 3 min"),
        ("bleach(2 gal, 7.5%, cloudy)", "unscented bleach = 32 drops"),
        ("shock(5 L)", "prepared stock to add = 50 mL"),
        ("iodine(1 L, cloudy)", "10 drops"),
        ("iodine(1 quart, clear)", "5 drops"),
        ("latrine(camp, 41)", "toilets = 3"),
        ("latrine(cathole)", "200 ft"),
        ("mix(5 L, 50:1)", "100 mL"),
        ("dilute(10%, 1%, 1 L)", "stock solution = 100 mL"),
        ("percent(2%, 5 kg)", "100 g"),
        ("canning(5200 ft, dial)", "13 psi"),
        ("canning(1000 ft, weighted)", "10 psi"),
        ("canning(1001 ft, weighted)", "15 psi"),
        ("canning(5200 ft, peaches_hot_quarts, yellow_flesh)", "35 min"),
        ("cure(1 kg, 156, 6.25%)", "Cure #1 = 2.496 g"),
        ("cups(all-purpose flour, 2 cups)", "240 g"),
        ("cups(rolled oats, 89 g)", "1 cup"),
        ("food_stock(2, 2000 kcal/day, 5 kg, 3600 kcal/kg)", "estimated duration = 4.5 days"),
        ("food_stock(2, 2000 kcal/day, 1 kg, white rice, 1 kg, pinto beans)", "energy stored = 7120 kcal"),
        ("calories(male, 80 kg, 180 cm, 40)", "1730 kcal/day"),
        ("year_supply(2, 6)", "grain = 400 lb"),
        ("cooked(brown_parboiled_rice, 2 lb)", "15.5 cup"),
        ("cooked(lentils, 1 lb)", "7 cup"),
        ("cooked(instant_rolled_oats, 6 lb)", "70 cup"),
        ("cooked(spaghetti, 10.5 cups)", "2 lb"),
        ("cooked(pinto_beans, 2 lb)", "10.5 cup"),
        ("game_yield(deer, 100 lb)", "lower boneless estimate = 55 lb"),
        ("game_yield(hog, 250 lb)", "lower hot carcass estimate = 175 lb"),
        ("fridge(half_freezer, 32 h)", "time past guidance = 8 h"),
        ("plant(kale, spring, 2026-05-01)", "2026-04-03"),
        ("plant(pepper, spring, 2026-05-01)", "2026-05-15"),
        ("plant(tomato, indoors, 2026-05-01)", "2026-03-06"),
        ("plant(carrot, fall, 2026-10-01)", "2026-07-09"),
        ("garden(50 lb, 10 lb)", "50 ft"),
        ("garden(20 lb, kale)", "50 ft"),
        ("fertilizer(1 kg, 100 m^2, 200 m^2, 10%)", "20 kg"),
        ("animal_weight(cattle, 60 in, 50 in)", "600 lb"),
        ("due(hen, 2026-01-01)", "2026-01-22"),
        ("feed(6, 50 kg, 2.5%, 150 days, 20 kg)", "bales = 57"),
        ("feed(lactating_goat, 2, 10 days)", "100 lb"),
        ("livestock_water(horse, 2, 3 days)", "upper estimate = 130.2 gal"),
        ("livestock_water(hen, 100, 1 day)", "upper estimate = 8.4 gal"),
        ("firewood(white oak, 2 cords)", "58200000 BTU"),
        ("cords(white oak, 29100000 BTU, 50%)", "2 cords"),
        ("heatloss(surface, 100 ft^2, 40 deltaF, 20)", "200 BTU/h"),
        ("insulation(loose fiberglass, 10 in)", "22 ft²"),
        ("burn_time(propane, 1 gal, 30484 BTU/h)", "estimated runtime = 3 h"),
        ("burn_time(pellets, 3 lb, 8000 BTU/h)", "estimated runtime = 3 h"),
        ("propane_left(35 lb, 17 lb)", "18 lb"),
        ("snowload(2 ft, 20 lb/ft^3)", "40 lb/ft²"),
        ("snowload(2 ft, fresh)", "wet fresh snow = 42 lb/ft²"),
        ("inverter(400 W, 200 W, 12 V, 80%)", "continuous planning size = 500 W"),
        ("battery(runtime, 100 Ah, 12 V, 50%, 80%, 40 W)", "12 h"),
        ("solar(panel, 960 Wh, 4 h, 80%)", "300 W"),
        ("solar(tilt, 43, winter)", "58 °"),
        ("solar(controller, 480 W, 12 V)", "50 A"),
        ("hydro(20 ft, 10 gal/min)", "20 W"),
        ("wind_power(2 m, 10 m/s, 40%)", "769.69 W"),
        ("tire(30 psi, 300 K, 300 K)", "30 psi"),
        ("recovery(rating, 5000 lb)", "7500 lbf"),
        ("stopping(10 m/s, 2 s, 0.5)", "30.1972 m"),
        ("pace(800, 64, 100 m)", "1250 m"),
        ("offcourse(200 m, 30°)", "100 m"),
        ("map_scale(1 cm, 1:24000)", "240 m"),
        ("optical(4 m)", "7.13919 km"),
        ("angle_height(10 m, 45°, 2 m)", "12 m"),
        ("slope(1 m, 4 m)", "grade = 25 %"),
        ("twelfths(12 m, 3)", "6 m"),
        ("rope(500 lbf, general, knotted)", "25 lbf"),
        ("sling(100 lbf, 120°)", "100 lbf per leg"),
        ("pulley(200 lbf, 4, 50%)", "100 lbf"),
        ("concrete(4 ft, 4 ft, 4 in, 80 lb)", "whole bags = 9"),
        ("boardfeet(2 in, 6 in, 8 ft)", "8 board feet"),
        ("rafter(12 ft, 5)", "13 ft"),
        ("sandbags(50 ft, 2 ft)", "1050 bags"),
        ("sandbags(50 ft, 1 ft)", "400 bags"),
        ("ice(200 lb, white, travel)", "8 in"),
        ("ice(2450 lb, white, travel)", "14 in"),
        ("ice(5000 lb, clear, travel)", "10 in"),
        ("material_weight(2 m^3, 1000 kg/m^3)", "2000 kg"),
        ("material_weight(1 ft^3, concrete) to lb", "150"),
        ("wind_chill(20 degF, 20 mph)", "4.24278 °F"),
        ("frostbite(-20 degF, 20 mph)", "within 5 min"),
        ("heat_index(90 degF, 70%)", "105.922 °F"),
        ("heat_water(90 degF, hard, 3 hours)", "rest per hour = 50 min"),
        ("dewpoint(20 degC, 100%)", "20 °C"),
        ("lapse(20 degC, 0 m, 1000 m, standard)", "13.51 °C"),
        ("sun(times, 0, 0, 2026-03-20)", "Sunrise 06:05 UTC"),
        ("moon(2000-01-06, 18:14)", "approximate illuminated fraction = 0 %"),
        ("utc(21:00, -07:00)", "04:00 UTC (next UTC day)"),
        ("morse(encode, SOS)", "... --- ..."),
        ("morse(prosign, SOS)", "...---..."),
        ("morse(decode, -. ----- -.-. .- .-.. .-..)", "N0CALL"),
        ("dose(20 kg, 10 mg/kg, 20 mg/mL, 100 mg)", "volume = 5 mL"),
        ("concentration(ratio, 1:1000)", "1 mg/mL"),
        ("drip(100 mL, 30 min, 15)", "estimated drip rate = 50 drops/min"),
        ("burn_area(adult, head, left_arm)", "18 %"),
        ("parkland(adult, 80 kg, 25%)", "initial 24-hour volume = 4000 mL"),
        ("child_weight(5)", "18 kg"),
        ("maintenance(16 kg)", "52 mL/h"),
        ("ors(recipe)", "salt = 0.5 level tsp"),
        ("ors(plan_b, 12 kg)", "prepared oral rehydration solution = 900 mL"),
        ("oxygen(E, 1200 psi, 4 L/min)", "estimated time before reserve = 70 min"),
        ("pregnancy_due(2026-10-01)", "2027-07-08"),
        ("ascent(3000 m, 4000 m)", "minimum ascent nights for gain above 3,000 m = 2"),
        ("fallout(10 roentgen/h, 1 h)", "10 R/h"),
        ("fallout_dose(10 roentgen/h, 1 h, 2 h)", "approximate exposure = 6.47247 R"),
        ("fallout_time(10 roentgen/h, 1 h, 0 roentgen)", "modelled interval = 0 h"),
        ("shelter_pf(inside, 100 roentgen/h, 20)", "5 R/h"),
        ("shelter_pf(material, earth, 7.2 in)", "4"),
        ("radiation(rad, 1 Gy)", "100 rad"),
        ("radiation(rem, 1 Sv)", "100 rem"),
        ("ohm(12 V, 3 A)", "resistance = 4 ohm"),
        ("network(parallel, resistor, 100 ohm, 100 ohm)", "50 ohm"),
        ("divider(12 V, 10 kohm, 10 kohm)", "6 V"),
        ("led(12 V, 2 V, 20 mA)", "next E12 resistance = 560 ohm"),
        ("rcode(yellow violet red gold)", "resistance = 4700 ohm"),
        ("rcode(encode, 4.7 kohm, 5%)", "yellow violet red gold"),
        ("smd(01C)", "10000 ohm"),
        ("smd(01H)", "1000000000 ohm"),
        ("smd(472)", "4700 ohm"),
        ("smd(4R7)", "4.7 ohm"),
        ("capcode(104K)", "capacitance = 100000 pF"),
        ("time_constant(rc, 1 kohm, 1000 uF)", "time constant = 1 s"),
        ("reactance(inductor, 1000 Hz, 1 mH)", "6.28319 ohm"),
        ("resonance(frequency, 1 mH, 1 uF)", "5032.92 Hz"),
        ("coil(inductance, 1 in, 1 in, 19)", "19 µH"),
        ("transformer(120 V, 12 V, 5 A)", "ideal primary current = 0.5 A"),
        ("wire(20 A, 10 ft, 12 V)", "8 AWG copper"),
        ("wire(drop, 14, 15 A, 50 ft, 12 V)", "Wire ampacity is too low"),
        ("fuse(20 A, 30 A)", "25 A"),
        ("pack(lifepo4, 100 Ah, 4, 2)", "nominal energy = 2560 Wh"),
        ("regulator(linear, 13.8 V, 5 V, 0.5 A)", "4.4 W"),
        ("db(power, 100)", "20 dB"),
        ("swr(power, 100 W, 25 W)", "return loss = 6.0206 dB"),
        ("link_margin(30 dBm, 120 dB, 5 dBi, 2 dB, -100 dBm)", "link margin = 13 dB"),
        ("coax(lmr-400, 100 ft, 450 MHz)", "2.7 dB"),
        ("coax(rg-174, 50 ft, 100 MHz)", "4.2 dB"),
        ("stub(quarter, 100 MHz, 0.66)", "0.494658 m"),
        ("antenna(dipole, 7.8 MHz)", "total = 60 ft"),
        ("ac(power, 120 V, 10 A, 80%)", "real power = 960 W"),
        ("lora(10, 7, 125 kHz)", "packet airtime = 41.216 ms"),
        ("offset(2m, minus, 146.94 MHz)", "repeater input = 146.34 MHz"),
    ];
    let mut names = BTreeSet::new();
    let mut failures = Vec::new();
    for (expression, expected) in cases {
        let answer = calculate(expression);
        names.insert(expression.split_once('(').unwrap().0);
        if !answer["result"].as_str().is_some_and(|r| r.contains(expected))
            || answer["formula"].as_str().is_none_or(str::is_empty)
        {
            failures.push(format!("{expression}: expected {expected:?}, got {answer}"));
        }
    }
    assert_eq!(names, functions().map(|entry| entry.0).collect());
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn malformed_calls_return_their_usage() {
    for &(name, usage, _) in functions() {
        let result = calculate(&format!("{name}()"));
        assert_eq!(result["error"]["type"], "calc_failed", "{name}: {result}");
        assert!(result["error"]["detail"].as_str().unwrap().ends_with(&format!("\nUsage: {usage}")), "{result}");
    }
    for expression in ["wire(10 W, 2 ft, 12 V)", "canning(6000 ft, microwave)", "bleach(10 L, 1%, clear)", "fallout(20 Gy, 72 h)"] {
        let result = calculate(expression);
        assert!(result["error"]["detail"].as_str().unwrap().contains("\nUsage: "), "{result}");
    }
}

#[test]
fn critical_calculations_embed_safety_text() {
    let cases = [
        ("dose(20 kg, 10 mg/kg, 20 mg/mL, 100 mg)", "prescribed maximum"),
        ("fallout(10 roentgen/h, 1 h)", "measured reading overrides"),
        ("canning(5200 ft, dial)", "Pressure-can low-acid foods"),
        ("cure(1 kg, 156, 6.25%)", "precision scale"),
        ("burn_time(propane, 1 gal, 30484 BTU/h)", "CO alarm"),
        ("shock(5 L)", "2 US gallons"),
        ("transformer(120 V, 12 V, 5 A)", "Capacitors"),
        ("wire(20 A, 10 ft, 12 V)", "ampacity"),
        ("pack(lifepo4, 100 Ah, 4, 2)", "lithium"),
        ("sling(100 lbf, 120°)", "rated gear"),
        ("ice(200 lb, white, travel)", "Ice is never fully safe"),
        ("snowload(2 ft, 20 lb/ft^3)", "cannot certify a roof"),
    ];
    for (expression, expected) in cases {
        let result = calculate(expression);
        assert!(result["caution"].as_str().is_some_and(|caution| caution.contains(expected)), "{expression}: {result}");
    }
}

#[test]
fn lunar_times_agree_with_the_boise_ephemeris() {
    // 15:35 MST = 22:35 UTC on December 22.
    // https://www.timeanddate.com/astronomy/@11788906
    let moon = calculate("moon(times, 43.615, -116.202, 2026-12-22)");
    let rise = moon["result"].as_str().unwrap_or("").lines().find_map(|line| line.strip_prefix("Moonrise 22:"))
        .unwrap_or_else(|| panic!("{moon}"));
    let minute = rise[..2].parse::<i32>().unwrap();
    assert!((minute - 35).abs() <= 5, "{moon}");
    let before = calculate("moon(position, 43.615, -116.202, 2026-12-22, 21:00)");
    assert!(before["result"].as_str().unwrap().contains("below the apparent horizon"), "{before}");
}

fn review_result(expression: &str) -> String {
    let reply = calculate(expression);
    reply["result"].as_str().unwrap_or_else(|| panic!("{expression}: {reply}")).to_owned()
}

fn review_error(expression: &str, expected: &str) {
    let reply = calculate(expression);
    assert_eq!(reply["error"]["type"], "calc_failed", "{reply}");
    assert!(reply.to_string().contains(expected), "{reply}");
}

#[test]
fn review_bleach_published_doses() {
    for (volume, condition, drops) in [("1 L", "clear", 2), ("1 L", "cloudy", 4), ("1 qt", "clear", 2), ("1 gal", "cloudy", 16)] {
        assert!(review_result(&format!("bleach({volume}, 7.5%, {condition})")).contains(&format!("unscented bleach = {drops} drops")));
    }
}

#[test]
fn review_disinfectants_warn_about_parasites_and_label() {
    for expression in ["bleach(1 L, 7.5%, clear)", "shock(20 L)", "iodine(1 L, clear)"] {
        assert!(calculate(expression)["caution"].as_str().unwrap().contains("Cryptosporidium"), "{expression}");
    }
    assert!(calculate("bleach(1 L, 7.5%, clear)")["caution"].as_str().unwrap().starts_with("Follow the product label"));
}

#[test]
fn review_peaches_require_yellow_flesh() {
    review_error("canning(5200 ft, peaches_hot_quarts)", "yellow_flesh");
    review_error("canning(5200 ft, peaches_hot_quarts, white_flesh)", "Freeze white-flesh peaches");
    assert!(review_result("canning(5200 ft, peaches_hot_quarts, yellow_flesh)").starts_with("35 min"));
    let caution = calculate("canning(5200 ft, peaches_hot_quarts, yellow_flesh)")["caution"].as_str().unwrap().to_owned();
    assert!(caution.contains("Freeze white-flesh peaches"), "{caution}");
    assert!(!caution.contains("Pressure-can"), "{caution}");
}

#[test]
fn review_refrigeration_discards_after_uncooled_outage() {
    let reply = calculate("fridge(fridge, 4 h)");
    let caution = reply["caution"].as_str().unwrap();
    for fact in ["4 hours without power or another cold source", "40 °F", "outage duration alone"] {
        assert!(caution.contains(fact), "{reply}");
    }
}

#[test]
fn review_quoted_kind_from_voice_replay() {
    let reply = calculate(r#"fridge("fridge", 6 h)"#);
    assert!(reply["caution"].as_str().is_some_and(|caution|
        caution.contains("4 hours without power or another cold source")), "{reply}");
    assert_eq!(calculate(r#"cups("all-purpose flour", 2 cups)"#)["result"], "240 g");
}

#[test]
fn review_mppt_output_above_pv_input_current() {
    review_error("solar(controller, 10 A)", "array watts");
    assert!(review_result("solar(controller, 400 W, 12 V)").starts_with("41.6667 A"));
    assert!(calculate("solar(controller, 400 W, 12 V)")["caution"].as_str().unwrap().contains("PV input current"));
}

#[test]
fn review_ice_stays_within_applicable_weight_table() {
    review_error("ice(5000 lb, clear)", "travel|stationary");
    assert!(review_result("ice(5000 lb, clear, travel)").starts_with("10 in"));
    assert!(review_result("ice(5000 lb, clear, stationary)").starts_with("18 in"));
    review_error("ice(20001 lb, clear, travel)", "table");
    review_error("ice(5000 lb, white, stationary)", "clear ice");
}

#[test]
fn review_personnel_rope_requires_rated_equipment() {
    review_error("rope(5000 lbf, people, knotted)", "equipment rated for the intended use");
}

#[test]
fn review_altitude_warns_before_zero_ascent_nights() {
    let reply = calculate("ascent(0 m, 3000 m)");
    let caution = reply["caution"].as_str().unwrap();
    assert!(caution.contains("2,750 m") && caution.contains("3 nights") && caution.contains("500 m"), "{reply}");
    assert!(!reply["result"].as_str().unwrap().starts_with("minimum ascent nights"), "{reply}");
}

#[test]
fn review_drip_uses_only_the_labelled_iv_set_factor() {
    review_error("1 gtt to mL", "drip");
    review_error("drip(100 mL, 30 min)", "set label");
    assert!(review_result("drip(100 mL, 30 min, 60 gtt/mL)").contains("estimated drip rate = 200 drops/min"));
}

#[test]
fn review_denominator_grouping_with_powers_and_spelled_units() {
    assert_eq!(review_result("12 L / 0.008 m^3"), "1.5");
    assert_eq!(review_result("12 fluid ounces / 0.8 fluid ounces"), "15");
}

#[test]
fn review_capacitor_case_and_swr_display() {
    assert_eq!(review_result("network(series, Capacitor, 1 uF, 1 uF) to uF"), "0.5 uF");
    assert!(review_result("swr(ratio, 3)").starts_with("SWR = 3:1\n"));
}

#[test]
fn review_iec_2016_resistor_bands() {
    for (bands, expected) in [("brown black red", "tolerance = 20 %"), ("brown black pink orange", "tolerance = 0.05 %"),
        ("brown black red yellow", "tolerance = 0.02 %"), ("brown black red grey", "tolerance = 0.01 %"),
        ("brown black black red grey black", "temperature coefficient = 250 ppm/K"),
        ("brown black black red grey green", "temperature coefficient = 20 ppm/K"),
        ("brown black black red grey grey", "temperature coefficient = 1 ppm/K")] {
        assert!(review_result(&format!("rcode({bands})")).contains(expected), "{bands}");
    }
    assert!(review_result("rcode(brown black pink orange)").contains("resistance = 0.01 ohm"));
}

#[test]
fn review_daylight_uses_interval_containing_the_utc_instant() {
    let minutes = |time| review_result(&format!("sun(daylight_left, 0, -170, 2026-03-20, {time})")).split_whitespace()
        .next().unwrap().parse::<f64>().unwrap();
    assert!((320.0..340.0).contains(&minutes("00:00")));
    assert_eq!(minutes("12:00"), 0.0);
}

#[test]
fn review_livestock_water_depends_on_cattle_stage() {
    for (kind, gallons) in [("finishing_cattle", 22), ("bull", 30), ("cow_calf_pair", 35)] {
        assert!(review_result(&format!("livestock_water({kind}, 1, 1 day)")).contains(&format!("upper estimate = {gallons} gal")));
    }
    review_error("livestock_water(beef, 1, 1 day)", "finishing_cattle");
}
