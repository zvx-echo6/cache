use super::*;
use crate::dates;

pub(super) const FUNCTIONS: &[Function] = &[
    ("canning", "canning(elevation, dial|weighted) or canning(elevation, peaches_hot_quarts, yellow_flesh)", canning),
    ("cure", "cure(meat mass, tested recipe ppm, Cure #1 label percentage)", cure),
    ("cups", "cups(ingredient, volume or mass)", cups),
    ("food_stock", "food_stock(people, kcal per person per day, mass, food name or label kcal/kg[, mass, food or kcal/kg ...])", food_stock),
    ("calories", "calories(male|female, mass, height, age in years[, activity factor])", calories),
    ("year_supply", "year_supply(adults, months)", year_supply),
    ("cooked", "cooked(food, dry mass or desired cooked cups): brown_parboiled_rice, lentils, instant_rolled_oats, rolled_oats, chickpeas, spaghetti, medium_shells, large_shells, whole_wheat_shells, pinto_beans", cooked),
    ("game_yield", "game_yield(deer, field-dressed weight) or game_yield(beef|hog|lamb|goat, live weight)", game_yield),
    ("fridge", "fridge(fridge|full_freezer|half_freezer, outage duration)", fridge),
    ("plant", "plant(crop, spring|indoors, last frost date) or plant(crop, fall or days to maturity, first fall frost date)", plant),
    ("garden", "garden(required harvest mass, crop name or expected harvest mass per 10 ft)", garden),
    ("fertilizer", "fertilizer(nutrient mass per reference area, reference area, area, product nutrient fraction)", fertilizer),
    ("animal_weight", "animal_weight(cattle|horse|yearling_horse|weanling_horse|pig, girth, body length)", animal_weight),
    ("due", "due(cow|mare|ewe|goat|sow|rabbit|dog|cat|hen|duck|turkey|goose, date)", due),
    ("feed", "feed(count, weight per animal, dry matter fraction or mature_cattle|mature_horse, days, dry matter per bale) or feed(hen|lactating_goat, count, days)", feed),
    ("livestock_water", "livestock_water(finishing_cattle|bull|cow_calf_pair|dairy|horse|sheep|goat|pig|hen, head or pair count, days)", livestock_water),
];

const CANNING: &str = "Use the tested recipe for the food, preparation, jar size and altitude. Pressure-can low-acid foods. Keep the specified time, pressure and salt. Verify the gauge.";

fn canning(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://nchfp.uga.edu/how/can/canning-vegetables-and-vegetable-products/beans-snap-and-italian-pieces-green-and-wax/
    // https://nchfp.uga.edu/how/can/canning-fruit-and-fruit-products/peaches-halved-or-sliced/
    let [altitude, kind, extra @ ..] = a else { return Err(ARGS.into()) };
    if *kind == "peaches_hot_quarts" && extra != ["yellow_flesh"] {
        return Err("Confirm yellow_flesh for the tested process. Freeze white-flesh peaches. There is no tested home-canning process for them.".into());
    }
    let ft = f.quantity(altitude, "ft")?.max(0.0);
    if ft > 8000.0 { return Err("above 8,000 ft, obtain the tested high-altitude process from your extension service".into()); }
    let (result, unit, formula) = match (*kind, extra) {
        ("dial", []) => (11.0 + (ft / 2000.0).ceil().max(1.0) - 1.0, "psi", "USDA dial-gauge altitude bands for recipes specifying 11 psi at 0–2,000 ft, such as snap beans"),
        ("weighted", []) => (if ft <= 1000.0 { 10.0 } else { 15.0 }, "psi", "USDA weighted-gauge bands for recipes specifying 10 psi at 0–1,000 ft, such as snap beans"),
        ("peaches_hot_quarts", ["yellow_flesh"]) => {
            let minutes = if ft <= 1000.0 { 25.0 } else if ft <= 3000.0 { 30.0 } else if ft <= 6000.0 { 35.0 } else { 40.0 };
            return Ok(Answer::measure(minutes, "min", "USDA boiling-water recipe for ripe hot-packed yellow-flesh peaches in quart jars")?
                .caution("Use the tested boiling-water recipe for ripe yellow-flesh peaches, hot-packed in quart jars at the stated elevation. Freeze white-flesh peaches. There is no tested home-canning process for them."));
        }
        _ => return Err(ARGS.into()),
    };
    Ok(Answer::measure(result, unit, formula)?.caution(CANNING))
}

fn cure(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://fsistraining.fsis.usda.gov/pluginfile.php/34609/mod_resource/content/9/Directive%207620.3%2C%20Processing%20Inspectors%20Calculations%20Handbook.pdf#page=22
    let [mass, ppm, label] = a else { return Err(ARGS.into()) };
    let ppm = positive(f.scalar(ppm)?, "the tested recipe's ingoing nitrite ppm")?;
    let strength = fraction(f, label)?;
    if ppm > 156.0 || (strength - 0.0625).abs() > 1e-9 {
        return Err("this calculation is limited to Cure #1 at 6.25% sodium nitrite and at most 156 ppm for comminuted meat".into());
    }
    let amount = f.p(mass, "g")? * ppm / 1e6 / strength;
    Ok(Answer::readings(&[("Cure #1", amount, "g"), ("recipe nitrite", ppm, "ppm"), ("label nitrite", 6.25, "%")], "Cure #1 mass = meat mass × tested ingoing nitrite ppm / (1,000,000 × label nitrite fraction)")?
        .caution("Use a tested comminuted-meat recipe and its stated nitrite rate. Weigh Cure #1 with a suitable precision scale. Cure #2, bacon and whole-muscle processing have different requirements."))
}

// Publisher's measured ingredient weights per US cup.
// https://www.kingarthurbaking.com/learn/ingredient-weight-chart
const GRAMS_PER_CUP: &[(&str, f64)] = &[
    ("all-purpose flour", 120.0), ("bread flour", 120.0), ("whole wheat flour", 113.0),
    ("almond flour", 96.0), ("granulated sugar", 198.0), ("rolled oats", 89.0),
    ("long-grain rice", 198.0), ("cinnamon sugar", 200.0), ("almond butter", 272.0),
    ("almonds", 142.0), ("mashed sweet potatoes", 240.0), ("steel-cut oats", 140.0),
    ("vegetable oil", 198.0), ("red wheat berries", 184.0), ("sour cream", 227.0),
    ("yogurt", 227.0), ("semolina flour", 163.0), ("walnuts", 128.0),
];

fn cups(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [ingredient, amount] = a else { return Err(ARGS.into()) };
    let grams = table(GRAMS_PER_CUP, ingredient)?;
    if let Ok(volume) = f.n(amount, "cup") {
        Answer::measure(volume * grams, "g", "ingredient mass = US cups × measured grams per cup")
    } else {
        Answer::measure(f.n(amount, "g")? / grams, "cup", "US cups = ingredient mass / measured grams per cup")
    }
}

// USDA Standard Reference energy per 100 g of the specified uncooked edible food.
const FOOD_ENERGY: &[(&str, f64)] = &[
    // https://www.ars.usda.gov/ARSUserFiles/80400535/Data/SR/SR28/reports/sr28fg20.pdf
    ("white rice", 365.0), ("brown rice", 367.0), ("oats", 389.0),
    ("hard red winter wheat", 327.0), ("dry pasta", 371.0),
    // https://www.ars.usda.gov/ARSUserFiles/80400535/Data/SR/SR28/reports/sr28fg16.pdf
    // https://www.ars.usda.gov/ARSUserFiles/80400525/Data/SR27/reports/sr27fg16.pdf#page=62
    ("pinto beans", 347.0), ("red kidney beans", 337.0), ("black beans", 341.0),
    // https://www.ars.usda.gov/ARSUserFiles/80400535/Data/SR/SR28/reports/sr28fg19.pdf#page=736
    ("granulated sugar", 387.0),
    // https://www.ars.usda.gov/ARSUserFiles/80400525/Data/SR/SR28/reports/sr28fg01.pdf#page=553
    ("nonfat dry milk", 362.0),
    // https://www.ars.usda.gov/ARSUSERFILES/80400535/DATA/CLASSICS/USDA%20HANDBOOK%2074.PDF#page=51
    ("vegetable oil", 884.0),
];

fn food_stock(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [people, daily, inventory @ ..] = a else { return Err(ARGS.into()) };
    if inventory.is_empty() || inventory.len() % 2 != 0 { return Err(ARGS.into()); }
    let use_per_day = count(f, people)? * f.p(daily, "kcal/day")?;
    let mut stored = 0.0;
    for pair in inventory.as_chunks::<2>().0 {
        let kcal_per_kg = table(FOOD_ENERGY, pair[1]).map(|x| x * 10.0)
            .or_else(|_| f.p(pair[1], "kcal/kg"))?;
        stored += f.n(pair[0], "kg")? * kcal_per_kg;
    }
    Answer::readings(&[("energy stored", stored, "kcal"), ("estimated duration", stored / use_per_day, "days")],
        "stored energy = sum of item mass × USDA or label energy density, divided by daily group energy for duration")
}

fn calories(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://pubmed.ncbi.nlm.nih.gov/2305711/
    let [sex, mass, height, age, tail @ ..] = a else { return Err(ARGS.into()) };
    let sex = match *sex { "male" => 5.0, "female" => -161.0, _ => return Err(ARGS.into()) };
    let age = count(f, age)?;
    if !(19.0..=78.0).contains(&age) { return Err("outside the study's 19–78 year adult range".into()); }
    let base = 10.0 * f.p(mass, "kg")? + 6.25 * f.p(height, "cm")? - 5.0 * age + sex;
    if base <= 0.0 { return Err("invalid resting energy estimate".into()); }
    match tail {
        [] => Answer::measure(base, "kcal/day", "adult Mifflin–St Jeor resting energy estimate"),
        [activity] => Answer::readings(&[("resting energy", base, "kcal/day"), ("estimated total", base * positive(f.scalar(activity)?, "activity factor")?, "kcal/day")], "Mifflin–St Jeor resting energy and caller-supplied activity factor"),
        _ => Err(ARGS.into()),
    }
}

fn year_supply(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://extension.usu.edu/sanpete/files/Food_Storage_Book.pdf#page=9
    let [people, months] = a else { return Err(ARGS.into()) };
    let years = count(f, people)? * positive(f.scalar(months)?, "months")? / 12.0;
    Ok(Answer::readings(&[("grain", 400.0 * years, "lb"), ("dry beans", 60.0 * years, "lb"), ("powdered milk", 16.0 * years, "lb"), ("oil", 10.0 * years, "qt"), ("sugar", 60.0 * years, "lb"), ("salt", 8.0 * years, "lb")], "USU basic storage ration × adult-years")?
        .caution("This is a basic bulk inventory. Plan a varied, nutritionally complete diet with additional foods."))
}

fn cooked(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://foodbuyingguide.fns.usda.gov/AltText/AppendixB_Example9_Cereal_Rice
    // https://www.fna.usda.gov/sites/default/files/resource-files/LentilsDry.pdf
    // https://foodbuyingguide.fns.usda.gov/Home/About
    // https://foodbuyingguide.fns.usda.gov/files/Reports/USDA_FBG_Section4_Grains_YieldTable.pdf#page=12
    // https://foodbuyingguide.fns.usda.gov/files/Reports/USDA_FBG_Section2_Vegetables_YieldTable.pdf#page=5
    // https://foodbuyingguide.fns.usda.gov/files/Reports/USDA_FBG_Section2_Vegetables_YieldTable.pdf#page=9
    // https://foodbuyingguide.fns.usda.gov/Content/TablesFBG/USDA_FBG_Appendix_B.pdf#page=6
    let [food, mass] = a else { return Err(ARGS.into()) };
    let cups_per_lb = table(&[("brown_parboiled_rice", 7.75), ("lentils", 7.0),
        ("instant_rolled_oats", 70.0 / 6.0), ("rolled_oats", 45.4 / 4.0), ("chickpeas", 24.6 / 4.0),
        ("spaghetti", 5.25), ("medium_shells", 20.0 / 3.0), ("large_shells", 7.625),
        ("whole_wheat_shells", 7.625), ("pinto_beans", 5.25)], food)?;
    if let Ok(lb) = f.p(mass, "lb") {
        Answer::measure(lb * cups_per_lb, "cup", "approximate USDA cooked cups per dry pound × dry pounds")
    } else {
        Answer::measure(f.p(mass, "cup")? / cups_per_lb, "lb", "desired cooked US cups / approximate USDA cooked cups per dry pound")
    }
}

fn game_yield(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.pa.gov/agencies/pgc/huntingandtrapping/get-started-hunting/deer-hunting/deer-weight-chart
    // https://extension.okstate.edu/fact-sheets/helping-consumers-understand-custom-exempt-beef
    // https://extension.okstate.edu/fact-sheets/a-tool-to-help-consumers-evaluate-the-economics-of-purchasing-a-goat-or-a-sheep-agec-9505-a
    // https://extension.sdstate.edu/sites/default/files/2026-03/P-00327-v2.pdf#page=50
    let [kind, weight] = a else { return Err(ARGS.into()) };
    let lb = f.p(weight, "lb")?;
    if *kind == "deer" {
        return Answer::readings(&[("lower boneless estimate", lb * 0.55, "lb"), ("upper boneless estimate", lb * 0.61, "lb")],
            "range approximated from typical Pennsylvania Game Commission field-dressed and boneless values");
    }
    let (lo, hi) = table(&[("beef", (0.60, 0.64)), ("hog", (0.70, 0.75)), ("lamb", (0.44, 0.56)), ("goat", (0.40, 0.56))], kind)?;
    Answer::readings(&[("lower hot carcass estimate", lb * lo, "lb"), ("upper hot carcass estimate", lb * hi, "lb")],
        "live weight × extension dressing range. Packaged retail cuts weigh less")
}

fn fridge(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.cdc.gov/food-safety/foods/keep-food-safe-after-emergency.html
    let [kind, outage] = a else { return Err(ARGS.into()) };
    let limit = table(&[("fridge", 4.0), ("full_freezer", 48.0), ("half_freezer", 24.0)], kind)?;
    let hours = f.n(outage, "h")?;
    Ok(Answer::readings(&[("closed-appliance guidance", limit, "h"), ("outage", hours, "h"), ("time past guidance", (hours - limit).max(0.0), "h")], "CDC estimates for a closed refrigerator or freezer during an outage")?
        .caution("Discard refrigerated perishables after 4 hours without power or another cold source. Use a food thermometer and discard perishables held above 40 °F for 2 hours or more. The outage duration alone does not tell you how long food was above 40 °F. Follow CDC guidance for thawed freezer food."))
}

fn plant(a: &[&str], f: &mut Evaluator<'_>, now: &str) -> Calc {
    // https://extension.umd.edu/resource/growing-leafy-greens-home-garden/
    // https://www.extension.purdue.edu/extmedia/HO/HO-186-W.pdf#page=3
    // https://www.extension.purdue.edu/foodlink/food.php?food=potato
    // https://extension.unh.edu/blog/2018/03/how-do-i-know-when-start-seedlings-indoors
    // https://extension.unh.edu/blog/2019/03/what-best-way-start-growing-my-own-hot-peppers
    // https://ougfc.montana.edu/extension/carbon/documents/ygsuccessful%20beg.pdf#page=2
    let [crop, kind, date] = a else { return Err(ARGS.into()) };
    let frost = dates::day(date, now).ok_or("use YYYY-MM-DD or today for the frost date")?;
    let (lo, hi) = if *kind == "spring" {
        let (early, late) = match crop.to_ascii_lowercase().as_str() {
            "kale" | "collard" | "collards" | "mustard" => (-28, -21),
            "potato" => (-21, -21),
            "asparagus" | "broccoli" | "brussels sprouts" | "cabbage" | "horseradish"
            | "kohlrabi" | "leek" | "onion" | "peas" | "radish" | "rhubarb" | "spinach" | "turnip" => (-42, -28),
            "beet" | "carrot" | "cauliflower" | "celery" | "chard" | "chinese cabbage"
            | "lettuce" | "parsnip" => (-28, -14),
            "bean" | "beans" | "tomato" | "sweet corn" => (1, 1),
            "cucumber" | "eggplant" | "melon" | "okra" | "pepper" | "pumpkin"
            | "squash" | "sweet potato" => (14, 14),
            _ => return Err("no verified spring offset for that crop".into()),
        };
        (frost + early, frost + late)
    } else if *kind == "indoors" {
        let (early, late) = table(&[("tomato", (-56, -42)), ("pepper", (-70, -56)), ("eggplant", (-70, -70))], crop)?;
        (frost + early, frost + late)
    } else {
        let n = if *kind == "fall" {
            table(&[("beet", 65.0), ("broccoli", 70.0), ("brussels sprouts", 100.0), ("cabbage", 70.0),
                ("carrot", 70.0), ("cauliflower", 55.0), ("chinese cabbage", 70.0), ("kale", 55.0),
                ("kohlrabi", 55.0), ("leaf lettuce", 45.0), ("parsnip", 120.0), ("pea", 65.0),
                ("radish", 30.0), ("rutabaga", 90.0), ("turnip", 60.0)], crop)?
        } else { count(f, kind)? };
        if n > 365.0 { return Err("days to maturity exceeds one year".into()); }
        let planting = frost - n as i64 - 14;
        (planting, planting)
    };
    let start = dates::day_name(lo).ok_or(ARGS)?;
    let end = dates::day_name(hi).ok_or(ARGS)?;
    Ok(Answer::text(if lo == hi { start } else { format!("{start} through {end}") },
        "local frost date plus crop offset or autumn maturity and upper 14-day short-day buffer")?
        .caution("Check the local frost forecast, soil temperature and cultivar. Spring windows apply outdoors unless indoor starting was requested."))
}

fn garden(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Use the lower published yield when a range is available.
    // https://extension.umd.edu/resource/growing-leafy-greens-home-garden/
    // https://ougfc.montana.edu/extension/carbon/documents/ygsuccessful%20beg.pdf#page=2
    // https://www.pubs.ext.vt.edu/426/426-331/426-331.html..html
    // https://ag.purdue.edu/department/hla/extension/extension-publications-library/ext-pubs/ho-124-w.html
    let [needed, yield_per_row] = a else { return Err(ARGS.into()) };
    let yield_per_row = table(&[("asparagus", 3.0), ("bush beans", 3.0), ("lima beans", 2.0), ("pole beans", 6.0),
        ("beets", 8.0), ("beet greens", 4.0), ("broccoli", 4.0), ("brussels sprouts", 3.0),
        ("cabbage", 8.0), ("chinese cabbage", 20.0), ("carrot", 7.0), ("cauliflower", 8.0),
        ("chard", 7.0), ("kale", 4.0), ("collard", 4.0), ("sweet corn", 7.0), ("cucumber", 8.0),
        ("eggplant", 7.0), ("kohlrabi", 4.0), ("leek", 5.0), ("leaf lettuce", 5.0), ("head lettuce", 2.0),
        ("muskmelon", 15.0), ("mustard", 3.0), ("okra", 5.0), ("onion", 7.0), ("parsnip", 7.0),
        ("peas", 2.0), ("pepper", 5.0), ("potato", 10.0), ("sweet potato", 10.0), ("pumpkin", 25.0),
        ("rhubarb", 10.0), ("rutabaga", 15.0), ("spinach", 5.0), ("summer squash", 16.0),
        ("winter squash", 15.0), ("tomato", 15.0), ("turnip", 5.0), ("turnip greens", 5.0)],
        yield_per_row).or_else(|_| f.p(yield_per_row, "lb"))?;
    Answer::measure(10.0 * f.n(needed, "lb")? / yield_per_row, "ft", "row length = harvest target / lower published or supplied yield per 10 feet × 10 feet")
}

fn fertilizer(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [nutrient, reference, area, share] = a else { return Err(ARGS.into()) };
    let kg = f.n(nutrient, "kg")? * f.p(area, "m^2")? / f.p(reference, "m^2")? / positive(fraction(f, share)?, "product nutrient fraction")?;
    Answer::measure(kg, "kg", "fertilizer mass = recommended nutrient mass × area / reference area / product nutrient fraction")
}

fn animal_weight(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://extension.oregonstate.edu/sites/extd8/files/documents/51006/weightcalculator.pdf#page=1
    let [animal, girth, length] = a else { return Err(ARGS.into()) };
    let divisor = table(&[("cattle", 300.0), ("pig", 400.0), ("horse", 330.0),
        ("yearling_horse", 301.0), ("weanling_horse", 280.0)], animal)?;
    let weight = f.p(girth, "inch")?.powi(2) * f.p(length, "inch")? / divisor;
    let weight = if animal.eq_ignore_ascii_case("pig") && weight < 150.0 { weight + 7.0 } else { weight };
    Ok(Answer::measure(weight, "lb", "approximate pounds = girth² × length in inches / species factor, with OSU's light-pig adjustment")?
        .caution("Tape weight is an estimate. Use a scale for any treatment or load decision."))
}

fn due(a: &[&str], _: &mut Evaluator<'_>, now: &str) -> Calc {
    // https://www.msdvetmanual.com/multimedia/table/approximate-gestation-periods
    // Cow and mare use approximate days for the MSD 9- and 11-month entries.
    // https://www.msdvetmanual.com/reproductive-system/prolonged-gestation-in-cattle-and-sheep/overview-of-prolonged-gestation-in-cattle-and-sheep
    // https://extension.psu.edu/programs/4-h/counties/montgomery/programs/school-enrichment/embryology/hatching
    // https://www.extension.msstate.edu/agriculture/livestock/poultry/important-incubation-factors
    let [animal, date] = a else { return Err(ARGS.into()) };
    let days = table(&[("cow", 283), ("mare", 335), ("ewe", 150), ("goat", 150), ("sow", 114), ("rabbit", 31),
        ("dog", 63), ("cat", 65), ("hen", 21), ("duck", 28), ("turkey", 28), ("goose", 30)], animal)?;
    let day = dates::day(date, now).ok_or(ARGS)? + days;
    Ok(Answer::text(dates::day_name(day).ok_or(ARGS)?, "date + typical gestation or incubation days")?
        .caution("Gestation and incubation vary. A dog's estimate uses the ovulation date."))
}

fn feed(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.ndsu.edu/agriculture/ag-hub/ag-topics/livestock/grazing-management/farmers-should-take-stock-their-forage-supply-winter
    // https://extension.umn.edu/agriculture/animals-and-livestock/horse/ten-things-you-should-know-about-feeding-the-mature-horse
    // https://goats.langston.edu/nutritional-considerations/
    // https://extension.colostate.edu/resource/practical-feeding-methods-for-small-poultry-flocks/
    const NOTE: &str = "Estimate feed inventory. Age, body size, growth and the stage of production affect the actual ration. Include storage losses and check forage quality.";
    if let [kind, animals, days] = a {
        let per_day = table(&[("hen", 88.3 / 365.0), ("lactating_goat", 5.0)], kind)?;
        return Ok(Answer::measure(count(f, animals)? * f.p(days, "day")? * per_day, "lb",
            "higher extension feed-rate example × animals × days (5 lb dual-purpose layer or 110 lb high-producing doe)")?.caution(NOTE));
    }
    let [animals, mass, share, days, bale] = a else { return Err(ARGS.into()) };
    let share = table(&[("mature_cattle", 0.025), ("mature_horse", 0.025)], share).or_else(|_| fraction(f, share))?;
    let kg = count(f, animals)? * f.p(mass, "kg")? * share * f.p(days, "day")?;
    let bales = (kg / f.p(bale, "kg")?).ceil();
    Ok(Answer::readings(&[("dry matter", kg, "kg"), ("bales", bales, "")], "animals × body mass × daily dry matter fraction × days, divided by dry matter per bale")?.caution(NOTE))
}

fn livestock_water(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Adult planning ranges based on the stage-specific tables from NDSU Extension.
    // https://www.ndsu.edu/agriculture/extension/publications/livestock-water-requirements
    // Higher hot-weather reserves and the laying-hen table: https://extension.missouri.edu/publications/eq378
    // https://goats.langston.edu/nutritional-considerations/
    let [kind, head, days] = a else { return Err(ARGS.into()) };
    let (lo, hi) = table(&[("finishing_cattle", (8.0, 22.0)), ("bull", (14.0, 30.0)), ("cow_calf_pair", (13.0, 35.0)),
        ("dairy", (9.0, 45.0)), ("horse", (8.1, 21.7)),
        ("sheep", (1.0, 3.5)), ("goat", (0.5, 4.0)), ("pig", (2.0, 8.0)), ("hen", (0.048, 0.084))], kind)?;
    let x = count(f, head)? * f.p(days, "day")?;
    Ok(Answer::readings(&[("lower estimate", lo * x, "gal"), ("upper estimate", hi * x, "gal")], "extension water planning ranges × supplied head or cow/calf pair count × days")?
        .caution("Provide ample clean water. Heat, lactation, feed and animal size can raise demand substantially. Seek veterinary advice after water deprivation, especially in swine."))
}
