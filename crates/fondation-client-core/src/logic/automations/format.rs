//! Numbers of the automations (`AutomationFormat`).

/// A value that is not there: an em dash.
pub(super) const NONE: &str = "\u{2014}";

pub(super) fn cost(usd: f64) -> String {
    format!("${usd:.2}")
}

pub(super) fn tries_text(n: i64) -> String {
    if n == 1 {
        "1 try".into()
    } else {
        format!("{n} tries")
    }
}

/// "$3.40".
#[uniffi::export]
pub fn automation_cost_text(usd: Option<f64>) -> String {
    usd.map_or(NONE.into(), cost)
}

/// "<1 min", "22 min", "2 h 05".
#[uniffi::export]
pub fn automation_minutes_text(minutes: Option<f64>) -> String {
    match minutes {
        None => NONE.into(),
        Some(m) if m < 1.0 => "<1 min".into(),
        Some(m) if m < 60.0 => format!("{} min", m.round() as i64),
        Some(m) => format!("{} h {:02}", m as i64 / 60, m as i64 % 60),
    }
}

#[uniffi::export]
pub fn automation_duration_text(ms: Option<i64>) -> String {
    automation_minutes_text(ms.map(|ms| ms as f64 / 60_000.0))
}

/// "75%" for 0.754.
#[uniffi::export]
pub fn automation_percent_text(rate: Option<f64>) -> String {
    rate.map_or(NONE.into(), |r| format!("{}%", (r * 100.0).round() as i64))
}

/// The order after the rows at `from` were dropped before the row `to` of the list as it was.
pub(super) fn moved(keys: &[String], from: &[u32], to: u32) -> Vec<String> {
    let is_moved = |i: usize| from.contains(&(i as u32));
    let pick = |wanted: bool| {
        let rows = keys.iter().enumerate();
        rows.filter(move |(i, _)| is_moved(*i) == wanted)
            .map(|(_, k)| k.clone())
    };
    let mut out: Vec<String> = pick(false).collect();
    let at = (0..to as usize)
        .filter(|i| !is_moved(*i))
        .count()
        .min(out.len());
    out.splice(at..at, pick(true));
    out
}
