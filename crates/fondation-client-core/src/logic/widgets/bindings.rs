//! `{{path | filter}}` (`CustomWidgetContext`, `JSONValue`).

use serde_json::{Map, Value};

use crate::logic::clock::LocalClock;
use crate::logic::dates::{iso_ms, parse_day};
use crate::logic::swift;
use crate::logic::viewer::json_number;

/// A number, a text that is one, or a boolean as 1 or 0.
pub(super) fn double(v: &Value) -> Option<f64> {
    match v {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => swift::trim_spaces(s).parse().ok(),
        Value::Bool(b) => Some(f64::from(u8::from(*b))),
        _ => None,
    }
    .filter(|n: &f64| n.is_finite())
}

pub(super) fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64() != Some(0.0),
        Value::String(s) => !matches!(s.as_str(), "" | "false" | "0"),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

/// How a value reads inside a text: whole numbers without ".0", two decimals at most.
pub(super) fn text(v: &Value) -> String {
    match v {
        Value::Null | Value::Object(_) => String::new(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => {
            let n = n.as_f64().unwrap_or(0.0);
            if n.round() == n && n.abs() < 1e15 {
                return (n as i64).to_string();
            }
            let s = format!("{n:.2}");
            s.trim_end_matches('0').trim_end_matches('.').into()
        }
        Value::String(s) => s.clone(),
        Value::Array(a) => a.iter().map(text).collect::<Vec<_>>().join(", "),
    }
}

/// ISO 8601, `yyyy-MM-dd`, or milliseconds from 1970, as a number or a text.
pub(super) fn date_ms(v: &Value) -> Option<i64> {
    if let Some(n) = double(v) {
        return Some(n as i64);
    }
    let s = v.as_str()?;
    iso_ms(s).or_else(|| Some(parse_day(s)? * 86_400_000))
}

/// What a binding can read.
#[derive(Clone, Copy)]
pub(super) struct Context<'a> {
    pub data: &'a Map<String, Value>,
    pub state: &'a Map<String, Value>,
    /// The row of a list.
    pub item: Option<&'a Value>,
    pub clock: LocalClock,
}

impl Context<'_> {
    fn lookup(&self, path: &str) -> Value {
        let mut parts = path.split('.').filter(|p| !p.is_empty());
        let head = parts.next();
        let first = |o: &Map<String, Value>, key: Option<&str>| match key {
            Some(key) => o.get(key).cloned(),
            None => Some(Value::Object(o.clone())),
        };
        let mut now = match head {
            Some("data") => first(self.data, parts.next()),
            Some("state") => first(self.state, parts.next()),
            Some("item") => self.item.cloned(),
            Some("now") => return self.clock.now_ms.into(),
            _ => None,
        };
        for p in parts {
            now = match now {
                Some(Value::Object(mut o)) => o.remove(p),
                Some(Value::Array(mut a)) => match p.parse::<usize>() {
                    Ok(i) if i < a.len() => Some(a.swap_remove(i)),
                    _ => None,
                },
                _ => None,
            };
        }
        now.unwrap_or(Value::Null)
    }

    fn evaluate(&self, expression: &str) -> Value {
        let mut parts = expression
            .split('|')
            .filter(|p| !p.is_empty())
            .map(swift::trim_spaces);
        let Some(path) = parts.next() else {
            return Value::Null;
        };
        parts.fold(self.lookup(path), |v, f| filter(f, v, self.clock))
    }

    /// A text that is one binding gives its value as it is; else the values go into the text.
    pub fn resolve(&self, value: &Value) -> Value {
        let Some(s) = value.as_str().filter(|s| s.contains("{{")) else {
            return value.clone();
        };
        let alone = swift::trim_spaces(s)
            .strip_prefix("{{")
            .and_then(|s| s.strip_suffix("}}"))
            .filter(|s| !s.contains("{{"));
        if let Some(expression) = alone {
            return self.evaluate(expression);
        }
        let mut out = String::new();
        let mut rest = s;
        while let Some((before, after)) = rest.split_once("{{") {
            let Some((expression, after)) = after.split_once("}}") else {
                break;
            };
            out += before;
            out += &text(&self.evaluate(expression));
            rest = after;
        }
        Value::String(out + rest)
    }
}

/// The numbers of an array, or those of its `y`.
fn numbers(v: &Value) -> impl Iterator<Item = f64> {
    v.as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| double(v).or_else(|| double(v.get("y")?)))
}

/// A filter this version does not know changes nothing.
pub(super) fn filter(name: &str, v: Value, clock: LocalClock) -> Value {
    let number = |f: fn(f64) -> Value| double(&v).map(f);
    let or_null = |n: Option<f64>| n.map_or(Value::Null, json_number);
    match name {
        "count" => match &v {
            Value::Array(a) => a.len().into(),
            Value::Object(o) => o.len().into(),
            Value::Null => 0.into(),
            _ => v,
        },
        "first" => v[0].clone(),
        "last" => v
            .as_array()
            .and_then(|a| a.last().cloned())
            .unwrap_or_default(),
        "max" => or_null(numbers(&v).reduce(f64::max)),
        "min" => or_null(numbers(&v).reduce(f64::min)),
        "sum" => json_number(numbers(&v).sum()),
        "round" => number(|n| json_number(n.round())).unwrap_or(v),
        "fixed1" => number(|n| format!("{n:.1}").into()).unwrap_or(v),
        "percent" => number(|n| format!("{}%", (n * 100.0).round() as i64).into()).unwrap_or(v),
        "upper" => text(&v).to_uppercase().into(),
        "lower" => text(&v).to_lowercase().into(),
        "not" => (!truthy(&v)).into(),
        "deg" => number(|n| format!("{}°", n.round() as i64).into()).unwrap_or(v),
        "weatherSymbol" => weather(double(&v).map_or(-1, |n| n as i64)).0.into(),
        "weatherText" => number(|n| weather(n as i64).1.into()).unwrap_or_default(),
        "hour" => date_ms(&v).map_or(Value::Null, |ms| {
            let hour = clock.hour(ms);
            if clock.hour24 {
                format!("{hour:02}").into()
            } else {
                clock.hour_text(hour).replace(":00", "").into()
            }
        }),
        "days" => date_ms(&v).map_or(Value::Null, |ms| {
            (clock.day(ms) - clock.today()).max(0).into()
        }),
        _ => v,
    }
}

/// SF Symbol and words of a WMO weather code, as Open-Meteo gives them.
fn weather(code: i64) -> (&'static str, &'static str) {
    match code {
        0 => ("sun.max.fill", "Clear"),
        1 => ("cloud.sun.fill", "Mostly clear"),
        2 => ("cloud.sun.fill", "Partly cloudy"),
        3 => ("cloud.fill", "Cloudy"),
        45 | 48 => ("cloud.fog.fill", "Fog"),
        51..=57 => ("cloud.drizzle.fill", "Drizzle"),
        61..=67 => ("cloud.rain.fill", "Rain"),
        80..=82 => ("cloud.rain.fill", "Showers"),
        71..=77 => ("cloud.snow.fill", "Snow"),
        85 | 86 => ("cloud.snow.fill", "Snow showers"),
        95..=99 => ("cloud.bolt.rain.fill", "Thunderstorm"),
        _ => ("cloud.sun.fill", "Fair"),
    }
}
