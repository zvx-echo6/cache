//! In formal unit expressions, a scalar followed by a unit is a single
//! denominator. Translate the multi-word US fluid-ounce name for fend as well.

use crate::{context, Deadline};
use fend_core::{evaluate_with_interrupt, SpanKind};

fn unit_char(c: char) -> bool {
    c.is_alphabetic() || matches!(c, '_' | '°' | 'µ' | 'Ω' | '%')
}

pub(super) fn prepare(input: &str, deadline: &Deadline) -> String {
    let normalized = prepare_pass(input, None);
    prepare_pass(&normalized, Some(deadline))
}

fn prepare_pass(input: &str, deadline: Option<&Deadline>) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    let mut quote = None;
    let mut escaped = false;
    let mut boundary = true;
    while let Some(c) = rest.chars().next() {
        if deadline.is_none() && quote.is_none() && boundary {
            if let Some(after_fluid) = rest.strip_prefix("fluid").filter(|s| s.starts_with(char::is_whitespace)) {
                let label = after_fluid.trim_start();
                let word = label.split(|ch: char| !unit_char(ch)).next().unwrap_or("");
                if matches!(word, "ounce" | "ounces") {
                    out.push_str("fluid_ounce");
                    rest = &label[word.len()..];
                    boundary = false;
                    continue;
                }
            }
        }
        rest = &rest[c.len_utf8()..];
        out.push(c);
        if let Some(q) = quote {
            if c == q && !escaped {
                quote = None;
            }
            escaped = c == '\\' && !escaped;
        } else if matches!(c, '"' | '\'') {
            quote = Some(c);
        } else if c == '/' && out[..out.len() - 1].trim_end().chars().last().is_some_and(|c| unit_char(c) || c == ')') {
            if let Some((denominator, remainder)) = deadline.and_then(|deadline| quantity_prefix(rest, deadline)) {
                out.push_str(" (");
                out.push_str(denominator);
                out.push(')');
                rest = remainder;
            }
        }
        boundary = !unit_char(c);
    }
    out
}

fn quantity_prefix<'a>(input: &'a str, deadline: &Deadline) -> Option<(&'a str, &'a str)> {
    let front = input.trim_start();
    let number_end = front.char_indices()
        .take_while(|(_, c)| c.is_ascii_digit() || matches!(c, '.' | '+' | '-' | 'e' | 'E' | '_'))
        .last().map(|(i, c)| i + c.len_utf8())?;
    front[..number_end].replace('_', "").parse::<f64>().ok()?;
    let unit = front[number_end..].trim_start();
    let mut rest = unit.trim_start_matches(unit_char);
    if unit.len() == rest.len() || rest.starts_with(|c: char| c.is_ascii_digit()) {
        return None;
    }
    let name = &unit[..unit.len() - rest.len()];
    if let Some(power) = rest.trim_start().strip_prefix('^') {
        let power = power.trim_start();
        let digits = power.strip_prefix(['-', '+']).unwrap_or(power);
        let after = digits.trim_start_matches(|c: char| c.is_ascii_digit());
        if after.len() == digits.len() || after.starts_with(|c: char| matches!(c, '.' | '^' | '(') || unit_char(c)) {
            return None;
        }
        rest = after;
    }
    // Probe in a separate context so constants and user variables keep fend's grammar.
    let test = evaluate_with_interrupt(&format!("1 {name}"), &mut context(), deadline).ok()?;
    if !test.get_main_result_spans().any(|span| span.kind() == SpanKind::Ident) {
        return None;
    }
    Some((&front[..front.len() - rest.len()], rest))
}

pub(super) fn evaluate(input: &str, deadline: &Deadline) -> Result<String, String> {
    if input.split(|c| !unit_char(c)).any(|unit| unit.eq_ignore_ascii_case("gtt")) {
        return Err("For IV calculations use drip(volume, duration, actual drop factor from the IV set label).".into());
    }
    let result = evaluate_with_interrupt(input, &mut context(), deadline)?;
    let main = result.get_main_result();
    let implicit_quotient = input.contains('/') && !input.split_whitespace().any(|word| matches!(word, "to" | "as" | "in"));
    if implicit_quotient && main.contains(" / ") && result.get_main_result_spans().any(|span| span.kind() == SpanKind::Ident) {
        // Fend can display mixed units even when their physical dimensions cancel.
        if let Ok(scalar) = evaluate_with_interrupt(&format!("({input}) to 1"), &mut context(), deadline) {
            return Ok(scalar.get_main_result().to_owned());
        }
    }
    if implicit_quotient && input.split(|c| !unit_char(c)).any(|unit| unit.ends_with("Wh") || unit.ends_with("Ah")) {
        // A quotient such as Wh/W or Ah/A is elapsed time. Fend itself checks
        // the dimension and does the conversion.
        if let Ok(duration) = evaluate_with_interrupt(&format!("({input}) to hours"), &mut context(), deadline) {
            return Ok(duration.get_main_result().to_owned());
        }
    }
    if let Some(value) = main.strip_suffix(" fluid_ounce").or_else(|| main.strip_suffix(" fluid_ounces")) {
        let label = if value == "1" { "fluid ounce" } else { "fluid ounces" };
        return Ok(format!("{value} {label}"));
    }
    Ok(main.to_string())
}
