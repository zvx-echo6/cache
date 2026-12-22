//! Named RF calls use fend to evaluate and normalize each argument before applying the formula.

use cache_tool::rf::{fresnel_radius_m, EFFECTIVE_EARTH_RADIUS_M, SPEED_OF_LIGHT_M_S};
use serde_json::{json, Value};

use crate::{assumptions, context, round_result, round_sig, Deadline};

enum Formula {
    Fspl,
    Fresnel,
    Horizon,
    WToDbm,
    DbmToW,
    Eirp,
}

impl Formula {
    fn named(name: &str) -> Option<Self> {
        Some(match name {
            "fspl" => Self::Fspl,
            "fresnel" => Self::Fresnel,
            "horizon" => Self::Horizon,
            "w_to_dbm" => Self::WToDbm,
            "dbm_to_w" => Self::DbmToW,
            "eirp" => Self::Eirp,
            _ => return None,
        })
    }

    fn usage(&self) -> &'static str {
        match self {
            Self::Fspl => "fspl(distance, frequency)",
            Self::Fresnel => "fresnel(distance, frequency[, distance_from_start])",
            Self::Horizon => "horizon(height1, height2)",
            Self::WToDbm => "w_to_dbm(power)",
            Self::DbmToW => "dbm_to_w(power)",
            Self::Eirp => "eirp(power, gain, loss)",
        }
    }

    fn calculate(&self, args: &[&str], fend: &mut Evaluator<'_>) -> Result<(f64, &'static str, &'static str), String> {
        Ok(match (self, args) {
            (Self::Fspl, [distance, frequency]) => {
                let d = positive(fend.quantity(distance, "m")?, "distance")?;
                let f = positive(fend.quantity(frequency, "Hz")?, "frequency")?;
                let loss = 20.0 * ((4.0 * std::f64::consts::PI / SPEED_OF_LIGHT_M_S).log10() + d.log10() + f.log10());
                (loss, "dB", "FSPL = 20 log10(4πdf/c), d in m, f in Hz, c = 299792458 m/s")
            }
            (Self::Fresnel, [distance, frequency, ..]) if args.len() <= 3 => {
                let d = positive(fend.quantity(distance, "m")?, "distance")?;
                let f = positive(fend.quantity(frequency, "Hz")?, "frequency")?;
                let d1 = match args.get(2) {
                    Some(at) => fend.quantity(at, "m")?,
                    None => d / 2.0,
                };
                if !(0.0..=d).contains(&d1) {
                    return Err("distance from start must be within the path".into());
                }
                (fresnel_radius_m(d1, d - d1, f), "m", "r₁ = sqrt((c/f) × d₁ × d₂ / (d₁ + d₂)), c = 299792458 m/s")
            }
            (Self::Horizon, [first, second]) => {
                let h1 = nonnegative(fend.quantity(first, "m")?, "height1")?;
                let h2 = nonnegative(fend.quantity(second, "m")?, "height2")?;
                let distance = (2.0 * EFFECTIVE_EARTH_RADIUS_M).sqrt() * (h1.sqrt() + h2.sqrt()) / 1000.0;
                (distance, "km", "d = sqrt(2Rₑh₁) + sqrt(2Rₑh₂), Rₑ = (4/3) × 6371008.8 m")
            }
            (Self::WToDbm, [power]) => {
                let watts = positive(fend.quantity(power, "W")?, "power")?;
                (watts_to_dbm(watts), "dBm", "P(dBm) = 10 log10(P(W)) + 30")
            }
            (Self::DbmToW, [power]) => {
                let dbm = fend.level(power, "dBm")?;
                let watts = 10.0_f64.powf((dbm - 30.0) / 10.0);
                (positive(watts, "converted power")?, "W", "P(W) = 10^((P(dBm) − 30)/10)")
            }
            (Self::Eirp, [power, gain, loss]) => {
                let (dbm, power_formula) = match fend.quantity(power, "dBm") {
                    Ok(dbm) => (dbm, "EIRP(dBm) = P(dBm) + gain(dBi) − loss(dB)"),
                    Err(_) => {
                        let watts = positive(fend.quantity(power, "W")?, "power")?;
                        (watts_to_dbm(watts), "EIRP(dBm) = 10 log10(P(W)) + 30 + gain(dBi) − loss(dB)")
                    }
                };
                let gain = fend.level(gain, "dB")?;
                let loss = nonnegative(fend.level(loss, "dB")?, "loss")?;
                (dbm + gain - loss, "dBm", power_formula)
            }
            _ => return Err(format!("use {}", self.usage())),
        })
    }
}

fn watts_to_dbm(watts: f64) -> f64 {
    10.0 * watts.log10() + 30.0
}

pub(super) fn positive(value: f64, name: &str) -> Result<f64, String> {
    if value > 0.0 { Ok(value) } else { Err(format!("{name} must be positive")) }
}

pub(super) fn nonnegative(value: f64, name: &str) -> Result<f64, String> {
    if value >= 0.0 { Ok(value) } else { Err(format!("{name} must be non-negative")) }
}

pub(super) struct Evaluator<'a> {
    ctx: fend_core::Context,
    deadline: &'a Deadline,
}

impl<'a> Evaluator<'a> {
    pub(super) fn new(deadline: &'a Deadline) -> Self {
        let mut ctx = context();
        let none = fend_core::CustomUnitAttribute::None;
        let alias = fend_core::CustomUnitAttribute::Alias;
        ctx.define_custom_unit_v1("dBm", "dBm", "!", &none);
        ctx.define_custom_unit_v1("dBd", "dBd", "!", &none);
        ctx.define_custom_unit_v1("dB", "dB", "!", &none);
        ctx.define_custom_unit_v1("dBi", "dBi", "dB", &alias);
        Self { ctx, deadline }
    }

    pub(super) fn eval(&mut self, expression: &str) -> Result<String, String> {
        let expression = crate::units::prepare(expression, self.deadline);
        let result = fend_core::evaluate_with_interrupt(&expression, &mut self.ctx, self.deadline);
        if self.deadline.fired.load(std::sync::atomic::Ordering::Relaxed) {
            return Err("took too long".into());
        }
        result.map(|r| r.get_main_result().to_owned()).map_err(|e| e.to_string())
    }

    pub(super) fn scalar(&mut self, expression: &str) -> Result<f64, String> {
        let rendered = self.eval(&format!("({expression}) to 16 sf"))?;
        if let Some(percent) = rendered.strip_suffix('%') {
            return Ok(real_number(percent.trim_end())? / 100.0);
        }
        real_number(&rendered)
    }

    pub(super) fn quantity(&mut self, expression: &str, unit: &str) -> Result<f64, String> {
        // The explicit conversion checks dimensions. Fend may render the
        // target in plural form, or with spaces around a compound unit's slash.
        // Fend also treats "in" as a conversion operator. At the end of a
        // quantity it unambiguously abbreviates inches.
        let inches = expression.strip_suffix("in")
            .filter(|prefix| prefix.ends_with(|c: char| c.is_ascii_digit() || c.is_whitespace()))
            .map(|prefix| format!("{} inch", prefix.trim_end()));
        let expression = inches.as_deref().unwrap_or(expression);
        let rendered = self.eval(&format!("(({expression}) to ({unit})) to 16 sf"))?;
        let value = rendered.strip_prefix("approx. ").unwrap_or(&rendered);
        let end = value.find(|c: char| !c.is_ascii_digit() && !matches!(c, '.' | '-' | '+' | 'e' | 'E'))
            .ok_or_else(|| format!("expected a value in {unit}"))?;
        let suffix = value[end..].trim();
        if suffix.is_empty() || suffix.starts_with(|c: char| matches!(c, '+' | '-')) {
            return Err(format!("expected a real value in {unit}"));
        }
        real_number(&value[..end])
    }

    pub(super) fn level(&mut self, expression: &str, unit: &str) -> Result<f64, String> {
        self.quantity(expression, unit).or_else(|_| self.scalar(expression))
    }
}

fn real_number(rendered: &str) -> Result<f64, String> {
    rendered.strip_prefix("approx. ").unwrap_or(rendered)
        .parse::<f64>().ok().filter(|v| v.is_finite())
        .ok_or_else(|| "expected a finite real number".to_string())
}

/// Split the formal call at its top-level commas, leaving parenthesized fend expressions intact.
pub(super) fn arguments(body: &str) -> Option<(Vec<&str>, &str)> {
    let mut args = Vec::new();
    let mut depth = 0;
    let mut start = 0;
    for (i, ch) in body.char_indices() {
        match ch {
            '(' => depth += 1,
            ')' if depth == 0 => {
                args.push(body[start..i].trim());
                return Some((args, body[i + 1..].trim()));
            }
            ')' => depth -= 1,
            ',' if depth == 0 => {
                args.push(body[start..i].trim());
                start = i + 1;
            }
            _ => {}
        }
    }
    None
}

pub(super) fn evaluate(expression: &str, deadline: &Deadline) -> Option<Result<Value, String>> {
    let (name, body) = expression.split_once('(')?;
    let formula = Formula::named(name.trim())?;
    Some((|| {
        let (args, suffix) = arguments(body).ok_or_else(|| format!("use {}", formula.usage()))?;
        let mut fend = Evaluator::new(deadline);
        let (value, unit, description) = formula.calculate(&args, &mut fend)?;
        if !value.is_finite() {
            return Err("RF result is out of range".into());
        }
        let result = if suffix.is_empty() {
            format!("{} {unit}", round_sig(value))
        } else if let Some(target) = suffix.strip_prefix("to ").filter(|s| !s.trim().is_empty()) {
            let converted = fend.eval(&format!("{value:e} {unit} to {target}"))?;
            round_result(converted.strip_prefix("approx. ").unwrap_or(&converted))
        } else {
            return Err(format!("use {} with an optional 'to <unit>'", formula.usage()));
        };
        Ok(json!({
            "ok": true, "expression": expression, "result": result, "exact": false,
            "assumptions": assumptions(expression), "formula": description,
        }))
    })().map_err(|detail| format!("{detail}\nUsage: {}", formula.usage())))
}
