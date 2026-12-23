use super::*;
use cache_tool::rf::SPEED_OF_LIGHT_M_S;
use std::f64::consts::TAU;

pub(super) const FUNCTIONS: &[Function] = &[
    ("ohm", "ohm(any two of volts, amps, ohms, watts)", ohm),
    ("network", "network(series|parallel, resistor|inductor|capacitor, quantity, quantity[, ...])", network),
    ("divider", "divider(input voltage, upper resistance, lower resistance)", divider),
    ("led", "led(supply voltage, LED forward voltage, current[, LED count])", led),
    ("rcode", "rcode(colour bands separated by spaces) or rcode(encode, resistance, tolerance)", rcode),
    ("smd", "smd(three- or four-digit SMD mark, R decimal mark, or EIA-96 mark)", smd),
    ("capcode", "capcode(three-digit code[, J|K|M]) or capcode(code immediately followed by J|K|M)", capcode),
    ("time_constant", "time_constant(rc|rl, resistance, capacitance or inductance[, fraction reached])", time_constant),
    ("reactance", "reactance(capacitor|inductor, frequency, capacitance or inductance)", reactance),
    ("resonance", "resonance(frequency, inductance, capacitance) or resonance(capacitance|inductance, frequency, known component)", resonance),
    ("coil", "coil(turns|inductance, winding radius, winding length, inductance or turn count)", coil),
    ("transformer", "transformer(primary volts, secondary volts, secondary amps)", transformer),
    ("wire", "wire(load current, one-way length, supply voltage[, drop limit]) or wire(drop, AWG, load current, one-way length, supply voltage)", wire),
    ("fuse", "fuse(continuous current, wire ampacity)", fuse),
    ("pack", "pack(cell voltage or lead_acid|lifepo4|nimh|alkaline|li_ion, cell capacity, series count, parallel count)", pack),
    ("regulator", "regulator(linear, input voltage, output voltage, current[, thermal resistance °C/W]) or regulator(diode, forward drop, current)", regulator),
    ("db", "db(power|voltage, ratio) or db(power|voltage, final, reference) or db(untopower|untovoltage|dbi, level dB)", db),
    ("swr", "swr(ratio, SWR), swr(power, forward W, reflected W), or swr(return_loss, dB)", swr),
    ("link_margin", "link_margin(EIRP dBm, path loss dB, receive gain dBi, receive loss dB, sensitivity dBm)", link_margin),
    ("coax", "coax(cable, cable length, frequency)", coax),
    ("stub", "stub(quarter|half, frequency, velocity factor or cable name)", stub),
    ("antenna", "antenna(dipole|vertical|radial|jpole, frequency)", antenna),
    ("ac", "ac(peak, RMS voltage) or ac(power, RMS voltage, RMS current, power factor)", ac),
    ("lora", "lora(payload bytes, spreading factor, bandwidth[, coding-rate index, preamble symbols, duty fraction])", lora),
    ("offset", "offset(band, plus|minus[, repeater output frequency])", offset),
];

// https://www.osha.gov/laws-regs/regulations/standardnumber/1910/1910.333
const MAINS: &str = "Disconnect mains and verify de-energization before work. Capacitors can hold charge after power-off. Use correctly rated protection and have mains equipment serviced by a qualified person.";
const DC: &str = "Sizing estimate. Check conductor ampacity after derating, terminations, insulation, routing and manufacturer limits. Fuse at the source and use a DC-rated fuse and holder with adequate interrupt capacity.";

fn ohm(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [first, second] = a else { return Err(ARGS.into()) };
    let kind = |f: &mut Evaluator<'_>, x: &str| {
        ["V", "A", "ohm", "W"].iter().enumerate().find_map(|(i, u)| f.p(x, u).ok().map(|n| (i,n))).ok_or(ARGS)
    };
    let (i, x) = kind(f, first)?;
    let (j, y) = kind(f, second)?;
    let (i, j, x, y) = if i < j { (i, j, x, y) } else { (j, i, y, x) };
    let (v, a) = match (i,j) {
        (0,1) => (x,y), (0,2) => (x,x/y), (0,3) => (x,y/x),
        (1,2) => (x*y,x), (1,3) => (y/x,x), (2,3) => ((x*y).sqrt(),(y/x).sqrt()),
        _ => return Err("supply two different electrical quantities".into()),
    };
    Ok(Answer::readings(&[("voltage",v,"V"),("current",a,"A"),("resistance",v/a,"ohm"),("power",v*a,"W")], "DC resistive circuit: V = IR, P = VI")?.caution(MAINS))
}

fn network(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [connection, kind, items @ ..] = a else { return Err(ARGS.into()); };
    if items.len() < 2 { return Err(ARGS.into()); }
    let unit = table(&[("resistor","ohm"),("capacitor","farad"),("inductor","henry")],kind)?;
    let reciprocal = match *connection { "series" => unit == "farad", "parallel" => unit != "farad", _ => return Err(ARGS.into()) };
    let mut sum = 0.0;
    for item in items {
        let x = f.p(item,unit)?;
        sum += if reciprocal { 1.0/x } else { x };
    }
    Answer::measure(if reciprocal { 1.0/sum } else { sum },unit,
        if reciprocal { "equivalent = inverse of sum of reciprocals" } else { "equivalent = sum of component values" })
}

fn divider(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [input, top, bottom] = a else { return Err(ARGS.into()) };
    let top = f.p(top,"ohm")?;
    let bottom = f.p(bottom,"ohm")?;
    Ok(Answer::measure(f.quantity(input,"V")? * bottom / (top+bottom),"V","unloaded output = Vin × lower resistor / total resistance")?
        .caution("A load connected to the divider changes its output."))
}

fn led(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [supply, forward, current, tail @ ..] = a else { return Err(ARGS.into()) };
    let count = match tail { [] => 1.0, [n] => count(f,n)?, _ => return Err(ARGS.into()) };
    let drop = positive(f.p(supply,"V")? - f.p(forward,"V")?*count,"voltage available across the resistor")?;
    let amps = f.p(current,"A")?;
    let r = drop/amps;
    let decade = 10_f64.powf(r.log10().floor());
    // IEC E12 preferred number series. Round upward to limit current.
    let selected = [1.0,1.2,1.5,1.8,2.2,2.7,3.3,3.9,4.7,5.6,6.8,8.2,10.0].into_iter()
        .map(|base| base*decade).find(|x| *x >= r).ok_or("resistance out of range")?;
    Answer::readings(&[("minimum resistor",r,"ohm"),("next E12 resistance",selected,"ohm"),
        ("dissipation at selected value",drop*drop/selected,"W")],"series resistor = (supply − sum of specified LED forward voltages) / target current")
}

// IEC 60062:2016, Table 1.
// https://cdn.standards.iteh.ai/samples/20940/4ae014b83a7c49adb888d27fd4b35b6b/IEC-60062-2016.pdf#page=9
const COLORS: [&str; 10] = ["black","brown","red","orange","yellow","green","blue","violet","grey","white"];
const TOLERANCE: &[(&str,f64)] = &[("brown",1.0),("red",2.0),("green",0.5),("blue",0.25),("violet",0.1),
    ("orange",0.05),("yellow",0.02),("grey",0.01),("gold",5.0),("silver",10.0)];
const TCR: &[(&str,f64)] = &[("black",250.0),("brown",100.0),("red",50.0),("orange",15.0),("yellow",25.0),
    ("green",20.0),("blue",10.0),("violet",5.0),("grey",1.0)];

fn band_colour(word: &str) -> &str {
    if word.eq_ignore_ascii_case("gray") { "grey" } else { word }
}

fn band_digit(word: &str) -> Option<usize> {
    let word = band_colour(word);
    COLORS.iter().position(|c| c.eq_ignore_ascii_case(word))
}

fn band_multiplier(word: &str) -> Result<i32,String> {
    match word.to_ascii_lowercase().as_str() {
        "gold" => Ok(-1), "silver" => Ok(-2), "pink" => Ok(-3),
        _ => band_digit(word).map(|d| d as i32).ok_or_else(|| format!("unknown colour {word}")),
    }
}

fn rcode(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    if let ["encode", res, tolerance] = a {
        let resistance = f.p(res,"ohm")?;
        let tol = 100.0*fraction(f,tolerance)?;
        let tol = if (tol - 20.0).abs() < 1e-6 { None } else {
            Some(TOLERANCE.iter().find(|(_,pct)| (*pct-tol).abs()<1e-6).map(|(name,_)| *name).ok_or("unsupported tolerance")?)
        };
        for digits in [2,3] {
            let exponent = resistance.log10().floor() as i32 - (digits-1);
            let significant = resistance / 10_f64.powi(exponent);
            if (significant.round()-significant).abs() > 1e-7 || !(-3..=9).contains(&exponent) || (tol.is_none() && digits == 3) { continue; }
            let significant = format!("{:.*}",0,significant);
            if significant.len() != digits as usize { continue; }
            let mut bands = significant.bytes().map(|b| COLORS[(b-b'0') as usize]).collect::<Vec<_>>();
            bands.push(match exponent { -3 => "pink", -2 => "silver", -1 => "gold", d => COLORS[d as usize] });
            if let Some(tol) = tol { bands.push(tol); }
            return Answer::text(bands.join(" "), "IEC 60062:2016 resistor colour bands for the supplied nominal value and tolerance");
        }
        return Err("resistance cannot be represented by four or five standard bands".into());
    }
    let [bands] = a else { return Err(ARGS.into()) };
    let bands: Vec<_> = bands.split_whitespace().collect();
    let digits = match bands.len() { 3 | 4 => 2, 5 | 6 => 3, _ => return Err("use three, four, five or six bands".into()) };
    let mut significant = 0;
    for band in &bands[..digits] { significant = 10*significant + band_digit(band).ok_or("invalid digit colour")?; }
    let value = significant as f64 * 10_f64.powi(band_multiplier(bands[digits])?);
    let tolerance = match bands.get(digits + 1) {
        Some(band) => table(TOLERANCE, band_colour(band))?,
        None => 20.0,
    };
    let mut readings = vec![("resistance",value,"ohm"),("tolerance",tolerance,"%")];
    if bands.len() == 6 { readings.push(("temperature coefficient",table(TCR,band_colour(bands[5]))?,"ppm/K")); }
    Answer::readings(&readings,"IEC 60062:2016 colour digit bands, multiplier, tolerance and optional temperature coefficient")
}

// https://www.bourns.com/docs/product-datasheets/cr-a.pdf#page=10
const E96: [u16;96] = [
    100,102,105,107,110,113,115,118,121,124,127,130,133,137,140,143,147,150,154,158,162,165,169,174,
    178,182,187,191,196,200,205,210,215,221,226,232,237,243,249,255,261,267,274,280,287,294,301,309,
    316,324,332,340,348,357,365,374,383,392,402,412,422,432,442,453,464,475,487,499,511,523,536,549,
    562,576,590,604,619,634,649,665,681,698,715,732,750,768,787,806,825,845,866,887,909,931,953,976,
];

fn smd(a: &[&str], _: &mut Evaluator<'_>, _: &str) -> Calc {
    let [mark] = a else { return Err(ARGS.into()) };
    let mark = mark.to_ascii_uppercase();
    if !mark.is_ascii() { return Err(ARGS.into()); }
    let (value, formula) = if mark.contains('R') {
        let p = mark.replace('R', ".");
        (p.parse::<f64>().map_err(|_| ARGS)?, "R denotes the decimal point in ohms")
    } else if (3..=4).contains(&mark.len()) && mark.bytes().all(|c| c.is_ascii_digit()) {
        let (digits, exponent) = mark.split_at(mark.len()-1);
        (digits.parse::<f64>().map_err(|_| ARGS)? * 10_f64.powi(exponent.parse().map_err(|_| ARGS)?), "numeric chip mark = significant digits × ten to final digit")
    } else if mark.len()==3 {
        let (digits, multiplier) = mark.split_at(2);
        let index = digits.parse::<usize>().map_err(|_| ARGS)?.checked_sub(1).ok_or(ARGS)?;
        let e = table(&[("Z",-3),("Y",-2),("X",-1),("A",0),("B",1),("C",2),("D",3),("E",4),("F",5),("G",6),("H",7)], multiplier)?;
        (*E96.get(index).ok_or(ARGS)? as f64 * 10_f64.powi(e), "Bourns EIA-96 index multiplied by letter factor")
    } else { return Err(ARGS.into()); };
    Answer::measure(nonnegative(value,"resistance")?,"ohm",formula)
}

fn capcode(a: &[&str], _: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://content.kemet.com/datasheets/KEM_C1086_U2J.pdf#page=2
    let (code, tolerance) = match a {
        [mark] if mark.is_ascii() && mark.len() == 4 => (&mark[..3],Some(&mark[3..])),
        [code] => (*code,None),
        [code,tol] => (*code,Some(*tol)),
        _ => return Err(ARGS.into()),
    };
    if code.len()!=3 || !code.bytes().all(|c| c.is_ascii_digit()) { return Err(ARGS.into()); }
    let exponent = code.as_bytes()[2]-b'0';
    let exponent = match exponent { 9 => -1, 8 => -2, n => i32::from(n) };
    let pf = code[..2].parse::<f64>().map_err(|_| ARGS)? * 10_f64.powi(exponent);
    let formula = "capacitor numeric mark encodes significant digits and multiplier in pF";
    if let Some(tol) = tolerance {
        Answer::readings(&[("capacitance",pf,"pF"),("tolerance",table(&[("J",5.0),("K",10.0),("M",20.0)],tol)?,"%")],formula)
    } else {
        Answer::measure(pf,"pF",formula)
    }
}

fn time_constant(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [kind,resistance,other,tail @ ..] = a else { return Err(ARGS.into()); };
    let resistance = f.p(resistance,"ohm")?;
    let (tau,formula) = match *kind {
        "rc" => (resistance * f.p(other,"farad")?, "RC time constant τ = RC"),
        "rl" => (f.p(other,"henry")? / resistance, "RL time constant τ = L/R"),
        _ => return Err(ARGS.into()),
    };
    let reached = match tail { [] => 1.0 - (-5.0_f64).exp(), [x] => fraction(f,x)?, _ => return Err(ARGS.into()) };
    if reached >= 1.0 { return Err("finite time requires a target below 100%".into()); }
    Answer::readings(&[("time constant",tau,"s"),("time to requested fraction",-tau*(-reached).ln_1p(),"s"),("target fraction",reached*100.0,"%")],formula)
}

fn reactance(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [kind,frequency,component] = a else { return Err(ARGS.into()); };
    let omega = TAU*f.p(frequency,"Hz")?;
    match *kind {
        "capacitor" => Answer::measure(1.0/(omega*f.p(component,"farad")?),"ohm","capacitive reactance magnitude = 1/(2πfC)"),
        "inductor" => Answer::measure(omega*f.p(component,"henry")?,"ohm","inductive reactance = 2πfL"),
        _ => Err(ARGS.into()),
    }
}

fn resonance(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    match a {
        ["frequency",l,c] => Answer::measure(1.0/(TAU*(f.p(l,"henry")?*f.p(c,"farad")?).sqrt()),"Hz","f = 1/(2π√LC)"),
        ["capacitance",hz,l] => Answer::measure(1.0/((TAU*f.p(hz,"Hz")?).powi(2)*f.p(l,"henry")?),"F","C = 1/((2πf)²L)"),
        ["inductance",hz,c] => Answer::measure(1.0/((TAU*f.p(hz,"Hz")?).powi(2)*f.p(c,"farad")?),"H","L = 1/((2πf)²C)"),
        _ => Err(ARGS.into()),
    }
}

fn coil(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [kind,radius,length,value] = a else { return Err(ARGS.into()); };
    let r = f.p(radius,"inch")?;
    let l = f.p(length,"inch")?;
    if l < 0.8*r { return Err("single-layer Wheeler approximation needs winding length at least 0.8 × radius".into()); }
    let factor = r*r/(9.0*r+10.0*l);
    match *kind {
        "turns" => Answer::measure((f.p(value,"microhenry")?/factor).sqrt(),"turns","single-layer Wheeler inductance: L in µH = r²N²/(9r + 10l)"),
        "inductance" => Answer::measure(factor*count(f,value)?.powi(2),"µH","single-layer Wheeler inductance: L in µH = r²N²/(9r + 10l)"),
        _ => Err(ARGS.into()),
    }
}

fn transformer(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [primary,secondary,current] = a else { return Err(ARGS.into()); };
    let ratio = f.p(primary,"V")?/f.p(secondary,"V")?;
    Ok(Answer::readings(&[("primary-to-secondary turns ratio",ratio,""),("ideal primary current",f.n(current,"A")?/ratio,"A"),
        ("primary-to-secondary impedance ratio",ratio*ratio,"")],"ideal transformer Vp/Vs = Np/Ns = Is/Ip; impedance transforms by turns ratio squared")?.caution(MAINS))
}

// Manufacturer's 60 °C copper column, including small-conductor limits. The
// assumptions match the older NEC table and current Southwire SER specification.
// https://www.southwire.com/medias/Power-Cable-Installation-Guide-Southwire.pdf
// https://cabletechsupport.southwire.com/en/tile/30/cable/55761/?country=US
const COPPER: &[(&str,i32,f64)] = &[
    ("14",14,15.0),("12",12,20.0),("10",10,30.0),("8",8,40.0),("6",6,55.0),("4",4,70.0),
    ("3",3,85.0),("2",2,95.0),("1",1,110.0),("1/0",0,125.0),("2/0",-1,145.0),
    ("3/0",-2,165.0),("4/0",-3,195.0),
];
// NFPA 70 240.6(A), including additional fuse sizes at the low end.
// https://docinfofiles.nfpa.org/files/AboutTheCodes/70/70_A2022_NEC_P10_FD_BallotFinal.pdf#page=144
const FUSES: &[f64] = &[1.0,3.0,6.0,10.0,15.0,20.0,25.0,30.0,35.0,40.0,45.0,50.0,60.0,70.0,
    80.0,90.0,100.0,110.0,125.0,150.0,175.0,200.0,225.0,250.0,300.0,350.0,400.0,450.0,500.0,600.0];

fn design_fuse(amps: f64) -> Result<f64,String> {
    FUSES.iter().copied().find(|fuse| *fuse >= 1.25*amps).ok_or_else(|| "outside the fuse table".into())
}

fn wire(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://courses.ems.psu.edu/ae868/book/export/html/967
    let (load, length, supply, tail, fixed) = match a {
        ["drop", gauge, load, length, supply] => (*load, *length, *supply, &[][..], Some(*gauge)),
        [load,length,supply,tail @ ..] => (*load, *length, *supply, tail, None),
        _ => return Err(ARGS.into()),
    };
    let amps = f.p(load,"A")?;
    let feet = f.n(length,"ft")?;
    let volts = f.p(supply,"V")?;
    let drop = match tail { [] => 0.03, [d] => positive(fraction(f,d)?,"drop limit")?, _ => return Err(ARGS.into()) };
    let fuse = design_fuse(amps)?;
    let mut candidates = COPPER.iter().map(|&(name,gauge,rating)| {
        let circular_mils = (5.0 * 92_f64.powf(f64::from(36-gauge)/39.0)).powi(2);
        let loss = 2.0*12.9*amps*feet/circular_mils;
        (name,rating,loss)
    });
    let (name, rating, loss) = if let Some(gauge) = fixed {
        candidates.find(|&(name, _, _)| name == gauge).ok_or("AWG outside the copper table")?
    } else {
        candidates.find(|&(_, rating, loss)| loss <= volts * drop && fuse <= rating)
            .ok_or("no listed copper gauge meets both the voltage-drop and ampacity limits")?
    };
    let fuse_result = if fuse <= rating { format!("Planning fuse = {} A", round_sig(fuse)) }
        else { "Wire ampacity is too low for this continuous load and its fuse.".into() };
    Ok(Answer::text(format!("{name} AWG copper\n60 °C reference ampacity = {} A\nVoltage drop = {} V ({}%)\n{fuse_result}",
        round_sig(rating), round_sig(loss),round_sig(100.0*loss/volts)),
        "round-trip DC loss = 2 × 12.9 × A × one-way ft / circular mils. Gauge also must support fuse ≥125% of continuous load")?.caution(DC))
}

fn fuse(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [load,wire_limit] = a else { return Err(ARGS.into()); };
    let fuse = design_fuse(f.p(load,"A")?)?;
    if fuse > f.p(wire_limit,"A")? { return Err("no listed fuse meets the load and supplied wire ampacity".into()); }
    Ok(Answer::measure(fuse,"A","first listed standard fuse at or above 125% of continuous load and within wire ampacity")?.caution(DC))
}

fn pack(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.victronenergy.com/upload/documents/Datasheet-BMS-12-200-EN.pdf
    // https://data.energizer.com/pdfs/E91NA0426.pdf
    // https://data.energizer.com/pdfs/nh15_1300gl1220.pdf
    // https://eu.industrial.panasonic.com/sites/default/pidseu/files/downloads/files/panasonic-batteries-short-form-catalog-2018-for-professionals_interactive_08_11_18.pdf#page=26
    let [cell,capacity,series,parallel] = a else { return Err(ARGS.into()); };
    let volts = table(&[("lead_acid",2.0),("lifepo4",3.2),("nimh",1.2),("alkaline",1.5),("li_ion",3.6)],cell)
        .or_else(|_| f.p(cell,"V"))? * count(f,series)?;
    let ah = f.p(capacity,"Ah")? * count(f,parallel)?;
    Ok(Answer::readings(&[("nominal pack voltage",volts,"V"),("capacity",ah,"Ah"),("nominal energy",volts*ah,"Wh")],
        "series adds nominal voltage, parallel adds Ah, energy = V × Ah")?
        .caution("Follow the pack and charger manufacturer instructions. Match cells and states of charge before paralleling, use a correctly designed lithium protection system, and protect wiring at the source."))
}

fn regulator(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Temperature rise needs the thermal resistance for the manufacturer's
    // actual package, board and airflow. Datasheets do not provide a universal θJA.
    match a {
        ["diode",drop,current] => Answer::measure(f.n(drop,"V")?*f.n(current,"A")?,"W","diode loss = specified forward drop × current"),
        ["linear",input,output,current,tail @ ..] => {
            let loss = nonnegative(f.p(input,"V")?-f.p(output,"V")?,"input minus output voltage")?*f.n(current,"A")?;
            match tail {
                [] => Answer::measure(loss,"W","linear regulator loss ≈ (input volts − output volts) × load current"),
                [theta] => Answer::readings(&[("regulator loss",loss,"W"),("estimated temperature rise",loss*f.p(theta,"K/W")?,"K")],
                    "linear loss ≈ (Vin − Vout)I; temperature rise = loss × supplied thermal resistance"),
                _ => Err(ARGS.into()),
            }
        }
        _ => Err(ARGS.into()),
    }
}

fn db(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    match a {
        ["power" | "voltage", ratio] => {
            let factor = if a[0] == "power" { 10.0 } else { 20.0 };
            Answer::measure(factor*positive(f.scalar(ratio)?,"ratio")?.log10(),"dB","dB = 10 log₁₀(power ratio) or 20 log₁₀(voltage ratio at equal impedance)")
        }
        ["power" | "voltage", final_value, reference] => {
            let (factor,unit) = if a[0] == "power" { (10.0,"W") } else { (20.0,"V") };
            Answer::measure(factor*(f.p(final_value,unit)?/f.p(reference,unit)?).log10(),"dB","dB = 10 log₁₀(power ratio) or 20 log₁₀(voltage ratio at equal impedance)")
        }
        ["untopower" | "untovoltage",level] => {
            let factor = if a[0] == "untopower" { 10.0 } else { 20.0 };
            Answer::measure(10_f64.powf(f.level(level,"dB")?/factor),"","ratio = ten raised to dB / 10 for power or / 20 for voltage")
        }
        ["dbi",level] => Answer::measure(f.level(level,"dBd")?+2.15,"dBi","dBi = dBd + ideal dipole reference gain of 2.15 dB"),
        _ => Err(ARGS.into()),
    }
}

fn swr(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let reflection = match a {
        ["ratio",ratio] => {
            let swr = f.scalar(ratio.strip_suffix(":1").unwrap_or(ratio))?;
            if swr<1.0 { return Err("SWR is at least 1:1".into()); }
            (swr-1.0)/(swr+1.0)
        }
        ["power",forward,back] => (f.n(back,"W")?/f.p(forward,"W")?).sqrt(),
        ["return_loss",loss] => 10_f64.powf(-positive(f.level(loss,"dB")?,"return loss")?/20.0),
        _ => return Err(ARGS.into()),
    };
    if !(0.0..1.0).contains(&reflection) { return Err("reflected power must be below forward power".into()); }
    let vswr = (1.0+reflection)/(1.0-reflection);
    if reflection == 0.0 {
        return Answer::text("SWR = 1:1\nreflected power = 0%\nreturn loss = infinite (ideal match)","ideal zero reflection");
    }
    Answer::readings(&[("SWR",vswr,":1"),("return loss",-20.0*reflection.log10(),"dB"),
        ("reflected power",100.0*reflection*reflection,"%"),("mismatch loss",-10.0*(1.0-reflection*reflection).log10(),"dB")],
        "SWR = (1 + |Γ|)/(1 − |Γ|), return loss = −20 log₁₀|Γ|, reflected power ratio = |Γ|²")
}

fn link_margin(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [eirp,path,gain,loss,threshold] = a else { return Err(ARGS.into()); };
    let rx = f.level(eirp,"dBm")? - nonnegative(f.level(path,"dB")?,"path loss")? + f.level(gain,"dB")? - nonnegative(f.level(loss,"dB")?,"receiver loss")?;
    let margin = rx - f.level(threshold,"dBm")?;
    Answer::readings(&[("receiver power",rx,"dBm"),("link margin",margin,"dB")],"received = EIRP − path loss + receive gain − receive loss; margin = received − sensitivity")
}

// Times Microwave and Belden product-specific attenuation tables.
// https://timesmicrowave.com/wp-content/uploads/2024/04/lmr-complete-guide.pdf#page=4
// https://timesmicrowave.com/wp-content/uploads/2022/06/lmr-400-datasheet.pdf
// https://timesmicrowave.com/wp-content/uploads/2022/06/lmr-240-datasheet.pdf
// https://catalog.belden.com/techdata/EN/8259_techdata.pdf
// https://catalog.belden.com/techdata/EN/8216_techdata.pdf
const CABLES: &[(&str,&[(f64,f64)])] = &[
    ("lmr-400",&[(30.0,0.7),(50.0,0.9),(150.0,1.5),(220.0,1.9),(450.0,2.7),(900.0,3.9),(1500.0,5.1),(1800.0,5.7),(2000.0,6.0),(2500.0,6.8),(5800.0,10.8),(8000.0,13.0)]),
    ("lmr-240",&[(30.0,1.3),(50.0,1.7),(150.0,3.0),(220.0,3.7),(450.0,5.3),(900.0,7.6),(1500.0,9.9),(1800.0,10.9),(2000.0,11.5),(2500.0,12.9),(5800.0,20.4),(8000.0,24.3)]),
    ("rg-213",&[(30.0,1.2),(50.0,1.6),(150.0,2.8),(220.0,3.5),(450.0,5.2),(900.0,8.0)]),
    ("rg-8x",&[(30.0,2.0),(50.0,2.5),(150.0,4.7),(220.0,6.0),(450.0,8.6),(900.0,12.8)]),
    ("rg-58",&[(1.0,0.4),(10.0,1.5),(50.0,3.7),(100.0,5.4),(200.0,8.1),(400.0,12.4),(700.0,17.7),(900.0,21.1),(1000.0,22.8)]),
    ("rg-174",&[(1.0,1.9),(10.0,3.3),(50.0,5.8),(100.0,8.4),(200.0,12.5),(400.0,19.0),(700.0,27.0),(900.0,31.0),(1000.0,34.0)]),
];

fn coax(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let [cable,length,freq] = a else { return Err(ARGS.into()); };
    let values = table(CABLES,cable)?;
    let hz = f.p(freq,"MHz")?;
    let [lo, hi] = values.windows(2).find(|window| (window[0].0..=window[1].0).contains(&hz)).ok_or("frequency outside the published table")? else { return Err(ARGS.into()); };
    let weight = (hz.sqrt()-lo.0.sqrt())/(hi.0.sqrt()-lo.0.sqrt());
    let per_100 = lo.1 + (hi.1 - lo.1)*weight;
    Answer::measure(per_100*f.n(length,"ft")?/100.0,"dB","nominal datasheet attenuation interpolated in square-root frequency and scaled to cable length")
}

fn stub(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Belden 8259 and Times Microwave LMR ordinary cable specifications.
    let [kind,freq,cable] = a else { return Err(ARGS.into()); };
    let divisor = table(&[("quarter",4.0),("half",2.0)],kind)?;
    let vf = table(&[("rg-58",0.66),("rg-174",0.66),("lmr-240",0.83),("lmr-400",0.84)],cable).or_else(|_| fraction(f,cable))?;
    Ok(Answer::measure(SPEED_OF_LIGHT_M_S*positive(vf,"velocity factor")?/(divisor*f.p(freq,"Hz")?),"m","stub length = c × cable velocity factor / frequency / wave divisor")?
        .caution("Printed velocity factor is nominal. Start long and trim or verify by measurement."))
}

fn antenna(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.arrl.org/single-band-dipoles
    // https://www.arrl.org/files/file/Public%20Service/TrainingModules/jpole-dual-band.pdf
    let [kind,freq] = a else { return Err(ARGS.into()); };
    let mhz = f.p(freq,"MHz")?;
    let answer = match *kind {
        "dipole" => Answer::readings(&[("total",468.0/mhz,"ft"),("per leg",234.0/mhz,"ft")],"ARRL starting length in feet = 468 / frequency in MHz")?,
        "vertical" | "radial" => Answer::measure(234.0/mhz,"ft","starting quarter-wave wire length in feet = 234 / frequency in MHz")?,
        "jpole" => Answer::readings(&[("long leg",3.0*234.0/mhz,"ft"),("short stub",234.0/mhz,"ft")],
            "starting lengths for 3/4-wave radiator and 1/4-wave stub with empirical wire shortening")?,
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution("Starting dimensions depend on the conductor and installation. Trim and tune while measuring SWR."))
}

fn ac(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    let answer = match a {
        ["peak",rms] => {
            let peak = f.n(rms,"V")?*2_f64.sqrt();
            Answer::readings(&[("peak",peak,"V"),("peak-to-peak",2.0*peak,"V")],"sine wave peak = √2 × RMS")?
        }
        ["power",volts,amps,pf] => {
            let apparent = f.n(volts,"V")?*f.n(amps,"A")?;
            Answer::readings(&[("apparent power",apparent,"VA"),("real power",apparent*fraction(f,pf)?,"W")],
                "apparent power = RMS V × RMS A; real power = apparent power × power factor")?
        }
        _ => return Err(ARGS.into()),
    };
    Ok(answer.caution(MAINS))
}

fn lora(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // Semtech SX1276/77/78/79 datasheet, explicit header and CRC enabled.
    // https://www.mouser.com/datasheet/2/761/sx1276-1278113.pdf#page=31
    let [bytes,sf,bw,options @ ..] = a else { return Err(ARGS.into()); };
    let bytes = count(f,bytes)?;
    let sf = count(f,sf)?;
    let bw = f.p(bw,"Hz")?;
    let (cr,preamble,duty) = match options {
        [] => (1.0,8.0,None),
        [cr,preamble] => (count(f,cr)?,count(f,preamble)?,None),
        [cr,preamble,duty] => (count(f,cr)?,count(f,preamble)?,Some(fraction(f,duty)?)),
        _ => return Err(ARGS.into()),
    };
    if bytes > 255.0 || !(7.0..=12.0).contains(&sf) || !(1.0..=4.0).contains(&cr) || preamble > 65535.0 {
        return Err("use 1–255 bytes, SF7–12, CR index 1–4 and a valid preamble".into());
    }
    let symbol = 2_f64.powf(sf)/bw;
    let de = if symbol > 0.016 { 1.0 } else { 0.0 };
    let payload = 8.0 + (((8.0*bytes-4.0*sf+28.0+16.0)/(4.0*(sf-2.0*de))).ceil()*(cr+4.0)).max(0.0);
    let seconds = symbol*(preamble+4.25+payload);
    let mut readings = vec![("packet airtime",seconds*1000.0,"ms")];
    if let Some(duty) = duty { readings.push(("whole packets per hour at supplied duty fraction",(3600.0*duty/seconds).floor(),"")); }
    Answer::readings(&readings,"Semtech LoRa airtime with explicit header, CRC and low-data-rate optimization when symbol time exceeds 16 ms")
}

fn offset(a: &[&str], f: &mut Evaluator<'_>, _: &str) -> Calc {
    // https://www.arrl.org/phone-patch-guidelines
    let [band,direction,tail @ ..] = a else { return Err(ARGS.into()); };
    let khz = table(&[("10m",100.0),("2m",600.0),("1.25m",1600.0),("70cm",5000.0),("33cm",12000.0),("23cm",12000.0)],band)?
        *table(&[("plus",1.0),("minus",-1.0)],direction)?;
    let mut readings = vec![("signed transmit offset",khz,"kHz")];
    if let [output] = tail { readings.push(("repeater input",f.p(output,"MHz")?+khz/1000.0,"MHz")); }
    else if !tail.is_empty() { return Err(ARGS.into()); }
    Ok(Answer::readings(&readings,"ARRL North American offset magnitude with operator-specified direction")?
        .caution("Verify the exact input frequency and offset against the repeater listing and local band plan."))
}
