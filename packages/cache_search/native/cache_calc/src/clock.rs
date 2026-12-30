//! Clock-time arithmetic in front of fend (docs/TOOLS.md, calculate). An expression that starts with a 24-hour clock time
//! `H:MM` or `HH:MM` has two machine forms and no others: `<time> + <duration>` or `<time> - <duration>` (one or more
//! durations, each a number and `h` or `min`), and `<time> - <time>` (the time from the second to the first). The result
//! is `HH:MM`; a result past midnight wraps and says how many days (`+1 day`). Any other expression is left to the other
//! layers, so a name(arguments) call that has a clock time among its arguments is not touched.

/// The failure detail for an expression that starts with a clock time but is none of the forms.
pub const CLOCK_FORMS: &str =
    "clock times work only as time +/- duration (a number with h or min, e.g. 09:00 + 6 h) or time - time (e.g. 17:30 - 09:00); write times as HH:MM on a 24-hour clock";
/// The failure detail for a time that is not on the clock.
pub const NOT_A_TIME: &str = "a clock time is HH:MM from 00:00 to 23:59";
/// The assumption line of every clock result.
pub const NOTE: &str = "24-hour clock; no date, time zone or daylight saving is applied";

const DAY: i64 = 24 * 60;
/// Longest duration accepted, in minutes (about 1,900 years): keeps the day count in range.
const MAX_MINUTES: f64 = 1.0e9;

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    /// Minutes since midnight, or None for a time that is not on the clock (25:00, 09:75).
    Clock(Option<i64>),
    Num(f64),
    Word(String),
    Plus,
    Minus,
    Other,
}

fn is_name_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

fn tokens(expression: &str) -> Vec<Tok> {
    let b: Vec<char> = expression.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < b.len() {
        let c = b[i];
        if c.is_whitespace() {
            i += 1;
        } else if c == '+' {
            out.push(Tok::Plus);
            i += 1;
        } else if c == '-' {
            out.push(Tok::Minus);
            i += 1;
        } else if c.is_ascii_digit() {
            let mut j = i;
            while j < b.len() && b[j].is_ascii_digit() {
                j += 1;
            }
            let hour_digits = j - i;
            // H:MM or HH:MM, not joined to anything else
            if (1..=2).contains(&hour_digits)
                && b.get(j) == Some(&':')
                && b.get(j + 1).is_some_and(|c| c.is_ascii_digit())
                && b.get(j + 2).is_some_and(|c| c.is_ascii_digit())
                && b.get(j + 3).is_none_or(|c| !(is_name_char(*c) || *c == '.' || *c == ':'))
            {
                let h: i64 = b[i..j].iter().collect::<String>().parse().unwrap_or(99);
                let m: i64 = b[j + 1..j + 3].iter().collect::<String>().parse().unwrap_or(99);
                out.push(Tok::Clock((h < 24 && m < 60).then_some(h * 60 + m)));
                i = j + 3;
                continue;
            }
            if b.get(j) == Some(&'.') && b.get(j + 1).is_some_and(|c| c.is_ascii_digit()) {
                j += 1;
                while j < b.len() && b[j].is_ascii_digit() {
                    j += 1;
                }
            }
            let text: String = b[i..j].iter().collect();
            out.push(text.parse().map(Tok::Num).unwrap_or(Tok::Other));
            i = j;
        } else if c.is_alphabetic() {
            let mut j = i;
            while j < b.len() && is_name_char(b[j]) {
                j += 1;
            }
            out.push(Tok::Word(b[i..j].iter().collect::<String>().to_lowercase()));
            i = j;
        } else {
            out.push(Tok::Other);
            i += 1;
        }
    }
    out
}

/// Minutes in one of `h` (hour) or `min` (minute) spellings.
fn unit_minutes(word: &str) -> Option<f64> {
    match word {
        "h" | "hr" | "hrs" | "hour" | "hours" => Some(60.0),
        "min" | "mins" | "minute" | "minutes" => Some(1.0),
        _ => None,
    }
}

fn hh_mm(minutes: i64) -> String {
    format!("{:02}:{:02}", minutes / 60, minutes % 60)
}

fn days_note(days: i64) -> String {
    let n = days.abs();
    let sign = if days < 0 { '-' } else { '+' };
    format!("{sign}{n} day{}", if n == 1 { "" } else { "s" })
}

/// `None` when the expression does not start with a clock time (it is not ours); otherwise the result and whether it is exact,
/// or the failure detail.
pub fn evaluate(expression: &str) -> Option<Result<(String, bool), &'static str>> {
    let toks = tokens(expression);
    let first = match toks.first() {
        Some(Tok::Clock(t)) => *t,
        _ => return None,
    };
    let Some(start) = first else { return Some(Err(NOT_A_TIME)) };
    let rest = &toks[1..];

    // time - time
    if let [Tok::Minus, Tok::Clock(second)] = rest {
        let Some(second) = second else { return Some(Err(NOT_A_TIME)) };
        let mut gap = start - second;
        let mut note = String::new();
        if gap < 0 {
            gap += DAY;
            note = format!(" ({})", days_note(1));
        }
        return Some(Ok((format!("{}{note}", hh_mm(gap)), true)));
    }

    // time +/- duration [+/- duration ...]
    let mut delta = 0.0f64;
    let mut terms = rest.chunks(3);
    let mut any = false;
    for term in &mut terms {
        let (sign, amount, unit) = match term {
            [Tok::Plus, Tok::Num(n), Tok::Word(w)] => (1.0, *n, w),
            [Tok::Minus, Tok::Num(n), Tok::Word(w)] => (-1.0, *n, w),
            _ => return Some(Err(CLOCK_FORMS)),
        };
        let Some(per) = unit_minutes(unit) else { return Some(Err(CLOCK_FORMS)) };
        delta += sign * amount * per;
        any = true;
    }
    if !any || !delta.is_finite() || delta.abs() > MAX_MINUTES {
        return Some(Err(CLOCK_FORMS));
    }
    let rounded = delta.round();
    let exact = (delta - rounded).abs() < 1e-9;
    let total = start + rounded as i64;
    let days = total.div_euclid(DAY);
    let note = if days == 0 { String::new() } else { format!(" ({})", days_note(days)) };
    Some(Ok((format!("{}{note}", hh_mm(total.rem_euclid(DAY))), exact)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(e: &str) -> String {
        evaluate(e).expect("ours").expect("ok").0
    }

    #[test]
    fn time_plus_and_minus_a_duration() {
        assert_eq!(ok("9:00 + 6 h"), "15:00");
        assert_eq!(ok("09:00 + 6 hours"), "15:00");
        assert_eq!(ok("09:00+45 min"), "09:45");
        assert_eq!(ok("09:00 + 1 h + 30 min"), "10:30");
        assert_eq!(ok("09:00 + 1.5 h"), "10:30");
        assert_eq!(ok("17:30 - 2 h"), "15:30");
        assert_eq!(ok("17:30 - 1 h - 45 min"), "15:45");
    }

    #[test]
    fn a_result_past_midnight_wraps_and_says_so() {
        assert_eq!(ok("22:00 + 6 h"), "04:00 (+1 day)");
        assert_eq!(ok("23:30 + 25 h"), "00:30 (+2 days)");
        assert_eq!(ok("01:00 - 2 h"), "23:00 (-1 day)");
        assert_eq!(ok("00:00 + 24 h"), "00:00 (+1 day)");
    }

    #[test]
    fn the_difference_of_two_times() {
        assert_eq!(ok("17:30 - 09:00"), "08:30");
        assert_eq!(ok("9:00 - 9:00"), "00:00");
        assert_eq!(ok("06:15 - 22:00"), "08:15 (+1 day)");
    }

    #[test]
    fn a_fractional_minute_is_rounded_and_inexact() {
        assert_eq!(evaluate("09:00 + 0.5 min").unwrap().unwrap(), ("09:01".to_string(), false));
        assert!(evaluate("09:00 + 6 h").unwrap().unwrap().1);
    }

    #[test]
    fn bad_forms_fail_and_other_expressions_are_not_ours() {
        assert_eq!(evaluate("25:00 + 1 h").unwrap(), Err(NOT_A_TIME));
        assert_eq!(evaluate("09:75 + 1 h").unwrap(), Err(NOT_A_TIME));
        assert_eq!(evaluate("09:00 + 6").unwrap(), Err(CLOCK_FORMS));
        assert_eq!(evaluate("09:00 + 6 kg").unwrap(), Err(CLOCK_FORMS));
        assert_eq!(evaluate("09:00 + 10:00").unwrap(), Err(CLOCK_FORMS));
        assert_eq!(evaluate("09:00").unwrap(), Err(CLOCK_FORMS));
        assert!(evaluate("6 h + 9:00").is_none());
        assert!(evaluate("fspl(1 km, 915 MHz)").is_none());
        assert!(evaluate("2026-12-27 + 3 days").is_none());
        assert!(evaluate("1/3").is_none());
    }
}
