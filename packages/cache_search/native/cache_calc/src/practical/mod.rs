//! Named calculations. Arguments are formal quantities evaluated by fend.

mod electronics;
mod field;
mod food;
mod medical;
mod water;
mod weather;
#[cfg(test)]
mod tests;

use crate::rf::{arguments, nonnegative, positive, Evaluator};
use crate::{assumptions, round_sig, units, Deadline};
use serde_json::{json, Value};

type Calculate = fn(&[&str], &mut Evaluator<'_>, &str) -> Calc;
type Function = (&'static str, &'static str, Calculate);
type Calc = Result<Answer, String>;
type Reading = (&'static str, f64, &'static str);

enum ResultValue {
    Text(String),
    Readings(Vec<Reading>),
}

struct Answer {
    value: ResultValue,
    formula: &'static str,
    caution: Option<&'static str>,
}

impl Answer {
    fn measure(value: f64, unit: &'static str, formula: &'static str) -> Calc {
        Self::readings(&[("", value, unit)], formula)
    }

    fn readings(values: &[Reading], formula: &'static str) -> Calc {
        if values.iter().any(|(_, value, _)| !value.is_finite()) {
            return Err("result is out of range".into());
        }
        Ok(Self { value: ResultValue::Readings(values.to_vec()), formula, caution: None })
    }

    fn text(value: impl Into<String>, formula: &'static str) -> Calc {
        Ok(Self { value: ResultValue::Text(value.into()), formula, caution: None })
    }

    fn caution(mut self, message: &'static str) -> Self {
        self.caution = Some(message);
        self
    }

    fn json(self, expression: &str, assumptions: &[&str], suffix: &str, f: &mut Evaluator<'_>) -> Result<Value, String> {
        let result = match self.value {
            ResultValue::Text(value) if suffix.is_empty() => value,
            ResultValue::Readings(values) if suffix.is_empty() => values.iter().map(|(key, value, unit)| {
                let number = round_sig(*value);
                let quantity = if unit.is_empty() || unit.starts_with(':') { format!("{number}{unit}") } else { format!("{number} {unit}") };
                if key.is_empty() { quantity } else { format!("{key} = {quantity}") }
            }).collect::<Vec<_>>().join("\n"),
            ResultValue::Readings(values) if values.len() == 1 && !values[0].2.is_empty() => {
                let target = suffix.strip_prefix("to ").ok_or("expected 'to <unit>' after the call")?;
                let (_, value, unit) = values[0];
                let converted = f.eval(&format!("{value:e} {unit} to {target}"))?;
                crate::round_result(converted.strip_prefix("approx. ").unwrap_or(&converted))
            }
            _ => return Err("this result has no single unit to convert".into()),
        };
        let mut reply = json!({
            "ok": true, "expression": expression, "result": result, "exact": false,
            "assumptions": assumptions, "formula": self.formula,
        });
        if let Some(caution) = self.caution {
            reply["caution"] = json!(caution);
        }
        Ok(reply)
    }
}

fn functions() -> impl Iterator<Item = &'static Function> {
    [electronics::FUNCTIONS, field::FUNCTIONS, food::FUNCTIONS, medical::FUNCTIONS, water::FUNCTIONS, weather::FUNCTIONS]
        .into_iter().flatten()
}

pub(super) fn evaluate(expression: &str, now: &str, deadline: &Deadline) -> Option<Result<Value, String>> {
    let (name, body) = expression.split_once('(').unwrap_or((expression, ""));
    let &(_, usage, run) = functions().find(|entry| entry.0 == name.trim())?;
    Some((|| {
        let (mut args, suffix) = arguments(body).ok_or("expected a complete function call")?;
        for arg in &mut args {
            if let Some(quoted) = arg.strip_prefix('"').and_then(|value| value.strip_suffix('"')) {
                *arg = quoted.trim();
            }
        }
        let mut fend = Evaluator::new(deadline);
        let input = units::prepare(expression, deadline);
        run(&args, &mut fend, now)?.json(expression, &assumptions(&input), suffix, &mut fend)
    })().map_err(|error: String| format!("{error}\nUsage: {usage}")))
}

const ARGS: &str = "missing, unknown or invalid arguments";

fn fraction(f: &mut Evaluator<'_>, text: &str) -> Result<f64, String> {
    let value = f.scalar(text)?;
    if (0.0..=1.0).contains(&value) { Ok(value) } else { Err("expected a fraction from 0 to 1 or a percent".into()) }
}

fn count(f: &mut Evaluator<'_>, text: &str) -> Result<f64, String> {
    let n = positive(f.scalar(text)?, "count")?;
    if n.fract() == 0.0 { Ok(n) } else { Err("expected a whole count".into()) }
}

fn table<K: Copy>(values: &[(&str, K)], key: &str) -> Result<K, String> {
    values.iter().find(|(name, _)| name.eq_ignore_ascii_case(key))
        .map(|(_, value)| *value).ok_or_else(|| format!("unknown kind {key:?}"))
}

impl Evaluator<'_> {
    fn p(&mut self, input: &str, unit: &str) -> Result<f64, String> {
        positive(self.quantity(input, unit)?, input)
    }

    fn n(&mut self, input: &str, unit: &str) -> Result<f64, String> {
        nonnegative(self.quantity(input, unit)?, input)
    }
}
