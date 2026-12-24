//! The cost and token report of the Usage page (`ActivityPages.swift`, `UsageExtras.swift`): what
//! `GET /api/usage` gives, put in the tables, the bars and the chart of the page.

use std::collections::HashMap;

use serde::Deserialize;

use super::figures::{capitalized, file_size, percent, usage_compact, usage_dollars};
use crate::logic::clock::LocalClock;
use crate::logic::dates::{civil_from_days, parse_day};
use crate::logic::plan::{CallPlan, grouped, refusal};

const DAY_MS: i64 = 86_400_000;
const HOUR_MS: i64 = 3_600_000;
/// The agents whose logs the machine reads, in the order of the page.
const AGENTS: [&str; 2] = ["claude", "codex"];

#[derive(Debug, Clone, Copy, Default, Deserialize)]
struct Amount {
    cost_usd: f64,
    total_tokens: u64,
}

/// A day or an hour.
#[derive(Debug, Deserialize)]
struct Period {
    #[serde(alias = "day", alias = "hour")]
    key: String,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    cost_usd: f64,
    sources: Option<HashMap<String, Amount>>,
}

#[derive(Debug, Deserialize)]
struct Model {
    source: String,
    provider: String,
    model: String,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    cost_usd: f64,
    rates: Option<Vec<f64>>,
    price_source: Option<String>,
}

#[derive(Debug, Deserialize)]
struct Project {
    name: String,
    threads: u64,
    messages: u64,
}

#[derive(Debug, Deserialize)]
struct Thread {
    title: String,
    deleted: Option<bool>,
    runs: u64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    cost_usd: f64,
}

#[derive(Debug, Deserialize)]
struct Scan {
    files_scanned: u64,
    files_cached: u64,
    bytes_scanned: u64,
}

#[derive(Debug, Deserialize)]
struct Progress {
    files_total: u64,
    files_done: u64,
    bytes_total: u64,
    bytes_done: u64,
}

#[derive(Debug, Deserialize)]
struct Report {
    since_ms: i64,
    by_day: Vec<Period>,
    by_hour: Option<Vec<Period>>,
    by_model: Vec<Model>,
    by_project: Vec<Project>,
    by_thread: Option<Vec<Thread>>,
    agent_scan: Option<Scan>,
}

#[derive(Debug, Deserialize)]
struct State {
    refreshing: Option<bool>,
    pending: Option<bool>,
    progress: Option<Progress>,
}

impl Period {
    fn amount(&self) -> Amount {
        Amount {
            cost_usd: self.cost_usd,
            total_tokens: self.input_tokens
                + self.output_tokens
                + self.cache_read_tokens
                + self.cache_write_tokens,
        }
    }

    /// The part of an agent. An older machine does not say it: all is Claude Code's.
    fn of(&self, agent: &str) -> Amount {
        match &self.sources {
            Some(s) => s.get(agent).copied().unwrap_or_default(),
            None if agent == "claude" => self.amount(),
            None => Amount::default(),
        }
    }
}

impl Model {
    fn tokens(&self) -> u64 {
        self.parts().iter().sum()
    }

    fn unpriced(&self) -> bool {
        self.price_source.as_deref() == Some("unpriced")
    }

    /// Dollars per million, in the order of the rates: input, output, cache read, cache write.
    fn rate(&self, i: usize) -> f64 {
        let rates = self.rates.as_deref().unwrap_or_default();
        rates.get(i).copied().unwrap_or(0.0)
    }

    fn id(&self) -> String {
        format!("{}/{}/{}", self.source, self.provider, self.model)
    }

    /// Input, cache read, cache write, output.
    fn parts(&self) -> [u64; 4] {
        [
            self.input_tokens,
            self.cache_read_tokens,
            self.cache_write_tokens,
            self.output_tokens,
        ]
    }

    fn costs(&self) -> [f64; 4] {
        let p = self.parts();
        [(0, 0), (1, 2), (2, 3), (3, 1)].map(|(part, rate)| p[part] as f64 * self.rate(rate) / 1e6)
    }
}

// ---- Reading ----

/// `days`: 1, 7, 30 or 90. `agents`: the logs of the agents too; the machine then answers at once
/// with the progress of a first scan.
#[uniffi::export]
pub fn usage_report_plan(days: u32, agents: bool, utc_offset_min: i32) -> CallPlan {
    CallPlan::get("/api/usage")
        .query("days", days.to_string())
        .query("agents", agents.to_string())
        .maybe("progress", agents.then_some("true"))
        .query("tz", utc_offset_min.to_string())
        .seconds(120)
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum UsageAnswer {
    /// The first scan of the logs runs: ask again in 1 s. `text` when it counts files.
    Scanning { part: f64, text: Option<String> },
    /// Show it. `again`: the machine makes a newer one, ask again in 2 s.
    Report { again: bool },
    /// Shown only when there is no report on screen.
    Failed { message: String },
}

/// `tries`: how many times a newer one was asked for already, fifteen at most.
#[uniffi::export]
pub fn usage_report_answer(status: u16, body: &str, tries: u32) -> UsageAnswer {
    let failed = |message: String| UsageAnswer::Failed { message };
    if status != 200 {
        return failed(match status {
            0 => "The daemon is not reachable.".into(),
            _ => refusal(body, &format!("HTTP {status}")),
        });
    }
    let state: Option<State> = serde_json::from_str(body).ok();
    let Some(state) = state else {
        return failed("Unreadable usage report.".into());
    };
    if state.pending == Some(true) {
        let p = state.progress.filter(|p| p.files_total > 0);
        return UsageAnswer::Scanning {
            part: p.as_ref().map_or(0.0, |p| {
                super::usage_scan_fraction(p.bytes_done, p.bytes_total, p.files_done, p.files_total)
            }),
            text: p.map(|p| {
                let n = |n: u64| grouped(n as i64);
                let (done, total) = (n(p.files_done), n(p.files_total));
                format!("Reading agent logs… {done} of {total} files")
            }),
        };
    }
    if serde_json::from_str::<Report>(body).is_err() {
        return failed("Unreadable usage report.".into());
    }
    UsageAnswer::Report {
        again: state.refreshing == Some(true) && tries < 15,
    }
}

// ---- The page ----

/// What the user chose on the page.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageChoice {
    pub days: u32,
    /// Tokens, else dollars.
    pub tokens: bool,
    /// `all`, or a provider of the report.
    pub provider: String,
    /// Agents whose logs may be shown, ids with commas (`activity.usage.agentSources`).
    pub agents: String,
    /// False: the user turned the usage of the agents off.
    pub agents_on: bool,
}

/// A line of the menu of the providers.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageProvider {
    pub id: String,
    pub label: String,
}

/// The share of an agent, beside the total.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageAgent {
    pub id: String,
    pub label: String,
    /// 0xRRGGBB; none: the color of the text.
    pub color: Option<u32>,
    pub amount: String,
    /// "62.4% of cost · 2.01M tokens".
    pub detail: String,
}

/// A point, as parts of the drawing: 0, 0 is where the axes meet.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct UsagePoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageLine {
    pub label: String,
    pub color: Option<u32>,
    pub points: Vec<UsagePoint>,
}

/// A mark of an axis, at a part of its length.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageTick {
    pub at: f64,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageChart {
    pub title: String,
    pub spoken: String,
    /// Nothing without the usage of the agents.
    pub lines: Vec<UsageLine>,
    pub x_ticks: Vec<UsageTick>,
    pub y_ticks: Vec<UsageTick>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum UsageNote {
    Nothing,
    /// "Agent usage is off", with a button that turns it on.
    AgentsOff,
    /// The provider chosen has no tokens by day.
    NoTokens,
}

/// A name and its value: "Cached input", "1.2M".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageFigure {
    pub label: String,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageSegment {
    pub label: String,
    pub text: String,
    /// 0 to 1; 0 is not drawn in the bar.
    pub part: f64,
    /// Of the color of the text.
    pub opacity: f64,
}

/// "Cost by type", "Tokens by type".
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageTypes {
    pub label: String,
    pub segments: Vec<UsageSegment>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageModelRow {
    /// For `usage_model_details`.
    pub id: String,
    pub name: String,
    pub title: String,
    pub claude: bool,
    pub cost: String,
    pub unpriced: bool,
    pub share: String,
    pub tokens: String,
    /// Length of its bar, 0 to 1.
    pub bar: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageTableRow {
    pub cells: Vec<String>,
    /// A conversation that was deleted.
    pub dimmed: bool,
}

/// The first column is text, the others are numbers.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageTable {
    pub header: Vec<String>,
    pub rows: Vec<UsageTableRow>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageReportView {
    pub providers: Vec<UsageProvider>,
    pub total: String,
    /// "1,204 sessions · API estimate".
    pub sessions: String,
    pub agents: Vec<UsageAgent>,
    pub chart: UsageChart,
    pub note: UsageNote,
    pub totals: Vec<UsageFigure>,
    pub types: Option<UsageTypes>,
    pub models: Vec<UsageModelRow>,
    /// By day, or by hour for the past 24 h; the newest first.
    pub periods: UsageTable,
    pub projects: Option<UsageTable>,
    pub conversations: Option<UsageTable>,
    pub footnotes: Vec<String>,
}

/// A row of the Breakdown, opened.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageModelDetails {
    pub name: String,
    pub color: Option<u32>,
    /// "Claude Code · 62% of cost".
    pub subtitle: String,
    pub figures: Vec<UsageFigure>,
    pub types: Vec<UsageTypes>,
    /// "1.2M tokens have no known price", with "Set price".
    pub unpriced: Option<String>,
}

/// Name of an agent: "Claude Code".
#[uniffi::export]
pub fn usage_agent_label(id: &str) -> String {
    match id {
        "claude" => "Claude Code".into(),
        "codex" => "Codex".into(),
        "opencode" => "OpenCode".into(),
        "cursor" => "Grok Build".into(),
        id => capitalized(id),
    }
}

fn color(id: &str) -> Option<u32> {
    match id {
        "claude" => Some(0xD97757),
        "opencode" => Some(0x5B9BBD),
        "cursor" => Some(0x8B8B8B),
        _ => None,
    }
}

/// "9 AM".
fn hour_text(clock: LocalClock, ms: i64) -> String {
    let h = clock.hour(ms);
    let half = if h < 12 { "AM" } else { "PM" };
    format!("{} {half}", (h + 11) % 12 + 1)
}

/// "Dec 9", of a day counted from 1970.
fn day_text(day: i64) -> String {
    UTC.month_day(day * DAY_MS)
}

const UTC: LocalClock = LocalClock {
    now_ms: 0,
    utc_offset_min: 0,
    hour24: false,
};

/// The start of the hour "2026-12-12T09", which is in UTC.
fn hour_ms(key: &str) -> Option<i64> {
    let (day, hour) = key.split_once('T')?;
    let hour: i64 = hour.parse().ok().filter(|h| (0..24).contains(h))?;
    Some(parse_day(day)? * DAY_MS + hour * HOUR_MS)
}

/// The key of the hour of an instant.
fn hour_key(ms: i64) -> String {
    let (y, m, d) = civil_from_days(ms.div_euclid(DAY_MS));
    let h = ms.rem_euclid(DAY_MS) / HOUR_MS;
    format!("{y:04}-{m:02}-{d:02}T{h:02}")
}

/// 1, 2, 2.5 or 5 times a power of ten, `least` or more.
fn round_step(least: f64) -> f64 {
    let base = 10f64.powf(least.log10().floor());
    let mut steps = [1.0, 2.0, 2.5, 5.0].into_iter().map(|s| s * base);
    steps.find(|s| *s >= least * 0.999).unwrap_or(base * 10.0)
}

fn types(label: &str, values: [f64; 4], text: impl Fn(f64) -> String) -> UsageTypes {
    let total = values.iter().sum::<f64>().max(0.000_001);
    let names = [
        ("Input", 0.6),
        ("Cache read", 0.3),
        ("Cache write", 0.72),
        ("Output", 1.0),
    ];
    let segment = |((name, opacity), v): (&(&str, f64), f64)| UsageSegment {
        label: (*name).into(),
        text: text(v),
        part: v / total,
        opacity: *opacity,
    };
    UsageTypes {
        label: label.into(),
        segments: names.iter().zip(values).map(segment).collect(),
    }
}

fn token_types(parts: [u64; 4]) -> UsageTypes {
    types("Tokens by type", parts.map(|p| p as f64), |v| {
        usage_compact(v as u64)
    })
}

fn sum4<T: Copy + Default + std::ops::Add<Output = T>>(
    all: impl Iterator<Item = [T; 4]>,
) -> [T; 4] {
    all.fold([T::default(); 4], |a, b| {
        std::array::from_fn(|i| a[i] + b[i])
    })
}

struct Page<'a> {
    r: &'a Report,
    choice: &'a UsageChoice,
    clock: LocalClock,
    allowed: Vec<&'static str>,
}

impl<'a> Page<'a> {
    fn new(r: &'a Report, choice: &'a UsageChoice, clock: LocalClock) -> Self {
        let named: Vec<&str> = choice.agents.split(',').collect();
        Page {
            r,
            choice,
            clock,
            allowed: AGENTS.into_iter().filter(|a| named.contains(a)).collect(),
        }
    }

    fn hourly(&self) -> bool {
        self.choice.days == 1
    }

    fn shows(&self, provider: &str) -> bool {
        self.choice.provider == "all" || self.choice.provider == provider
    }

    /// From the log of an agent that may be shown, not from a thread of Fondation.
    fn is_logged(&self, m: &Model) -> bool {
        self.allowed.contains(&m.source.as_str())
    }

    fn value(&self, a: Amount) -> f64 {
        if self.choice.tokens {
            a.total_tokens as f64
        } else {
            a.cost_usd
        }
    }

    fn model_value(&self, m: &Model) -> f64 {
        self.value(Amount {
            cost_usd: m.cost_usd,
            total_tokens: m.tokens(),
        })
    }

    fn text(&self, v: f64) -> String {
        if self.choice.tokens {
            usage_compact(v.max(0.0) as u64)
        } else {
            usage_dollars(v)
        }
    }

    fn models(&self) -> Vec<&'a Model> {
        let shown =
            |m: &&Model| self.shows(&m.provider) && (m.source == "fondation" || self.is_logged(m));
        let mut list: Vec<&Model> = self.r.by_model.iter().filter(shown).collect();
        list.sort_by(|a, b| self.model_value(b).total_cmp(&self.model_value(a)));
        list
    }

    /// The agents of the report.
    fn present(&self) -> Vec<&'static str> {
        let models = &self.r.by_model;
        let has = |a: &str| models.iter().any(|m| m.source == a && self.is_logged(m));
        AGENTS
            .into_iter()
            .filter(|a| has(a) && self.shows(a))
            .collect()
    }

    fn present_or_claude(&self) -> Vec<&'static str> {
        let present = self.present();
        if present.is_empty() {
            vec!["claude"]
        } else {
            present
        }
    }

    /// The tokens of a day come from the logs only.
    fn tokens_apply(&self) -> bool {
        self.choice.provider == "all" || AGENTS.contains(&self.choice.provider.as_str())
    }

    /// The agents that may be shown, together.
    fn period_amount(&self, p: &Period) -> Amount {
        let agents = self.allowed.iter().filter(|a| self.shows(a));
        agents.fold(Amount::default(), |sum, a| {
            let of = p.of(a);
            Amount {
                cost_usd: sum.cost_usd + of.cost_usd,
                total_tokens: sum.total_tokens + of.total_tokens,
            }
        })
    }

    /// The periods of the chart, each at its place, and how many places there are.
    fn places(&self) -> (Vec<(i64, Option<&'a Period>)>, i64) {
        if self.hourly() {
            // All the hours, those without activity too.
            let hours = self.r.by_hour.as_deref().unwrap_or_default();
            let of = |i: i64| {
                let key = hour_key(self.r.since_ms + i * HOUR_MS);
                (i, hours.iter().find(|h| h.key == key))
            };
            return ((0..24).map(of).collect(), 24);
        }
        let days = self.r.by_day.iter();
        let days: Vec<_> = days.filter_map(|d| Some((parse_day(&d.key)?, d))).collect();
        let first = days.iter().map(|d| d.0).min().unwrap_or(0);
        let last = days.iter().map(|d| d.0).max().unwrap_or(0);
        let days = days.into_iter().map(|(d, p)| (d - first, Some(p)));
        (days.collect(), last - first + 1)
    }

    fn chart(&self) -> UsageChart {
        let every = if self.hourly() { "Hourly" } else { "Daily" };
        let what = match self.choice.tokens {
            true => "processed tokens",
            false => "cost",
        };
        let mut chart = UsageChart {
            title: format!("{every} {what}"),
            spoken: format!("{every} {what} by provider"),
            lines: vec![],
            x_ticks: vec![],
            y_ticks: vec![],
        };
        let (places, count) = self.places();
        if !self.tokens_apply() || !self.choice.agents_on || places.is_empty() {
            return chart;
        }
        let agents = self.present_or_claude();
        let value = |p: Option<&Period>, a: &str| p.map_or(0.0, |p| self.value(p.of(a)));
        let all = places
            .iter()
            .flat_map(|(_, p)| agents.iter().map(|a| value(*p, a)));
        let most = all.fold(0.0, f64::max);
        let step = if most > 0.0 {
            round_step(most / 4.0)
        } else {
            0.0
        };
        let marks = if most > 0.0 {
            (most / step).ceil()
        } else {
            0.0
        };
        let middle = |i: i64| (i as f64 + 0.5) / count as f64;
        let height = |v: f64| if marks > 0.0 { v / (step * marks) } else { 0.0 };
        chart.lines = agents
            .iter()
            .map(|a| UsageLine {
                label: usage_agent_label(a),
                color: color(a),
                points: places
                    .iter()
                    .map(|(i, p)| UsagePoint {
                        x: middle(*i),
                        y: height(value(*p, a)),
                    })
                    .collect(),
            })
            .collect();
        chart.y_ticks = (0..=marks as i64)
            .map(|i| UsageTick {
                at: height(i as f64 * step),
                text: match i {
                    0 => "0".into(),
                    i => self.text(i as f64 * step),
                },
            })
            .collect();
        // About five dates or six hours, evenly spaced.
        let most = if self.hourly() { 6 } else { 5 };
        let steps = [1, 2, 3, 4, 7, 14, 21, 30, 60, 90];
        let step = steps.into_iter().find(|s| (count + s - 1) / s <= most);
        let first = self.r.by_day.iter().filter_map(|d| parse_day(&d.key)).min();
        chart.x_ticks = (0..count)
            .step_by(step.unwrap_or(count) as usize)
            .map(|i| UsageTick {
                at: middle(i),
                text: if self.hourly() {
                    hour_text(self.clock, self.r.since_ms + i * HOUR_MS)
                } else {
                    day_text(first.unwrap_or(0) + i)
                },
            })
            .collect();
        chart
    }

    fn agents(&self, logs: &[&Model], cost: f64, tokens: u64) -> Vec<UsageAgent> {
        let share = |part: f64, all: f64| if all > 0.0 { part / all * 100.0 } else { 0.0 };
        let agent = |id: &str| {
            let own = || logs.iter().filter(|m| m.source == id);
            let c: f64 = own().map(|m| m.cost_usd).sum();
            let t: u64 = own().map(|m| m.tokens()).sum();
            let (dollars, compact) = (usage_dollars(c), usage_compact(t));
            let (amount, detail) = if self.choice.tokens {
                let part = share(t as f64, tokens as f64);
                (compact, format!("{part:.1}% of tokens · {dollars}"))
            } else {
                let detail = format!("{:.1}% of cost · {compact} tokens", share(c, cost));
                (dollars, detail)
            };
            (t > 0).then(|| UsageAgent {
                id: id.into(),
                label: usage_agent_label(id),
                color: color(id),
                amount,
                detail,
            })
        };
        self.present().into_iter().filter_map(agent).collect()
    }

    fn model_rows(&self, models: &[&Model]) -> Vec<UsageModelRow> {
        let value = |m: &&Model| self.model_value(m);
        let total: f64 = models.iter().map(value).sum();
        let top = models.iter().map(value).fold(0.0, f64::max);
        let row = |m: &&Model| {
            let (log, v) = (self.is_logged(m), self.model_value(m));
            UsageModelRow {
                id: m.id(),
                name: m.model.clone(),
                title: match log {
                    true => m.model.clone(),
                    false => format!("{} (Fondation, {})", m.model, m.provider),
                },
                claude: m.provider == "claude",
                cost: match (log, m.unpriced()) {
                    (false, _) => "–".into(),
                    (_, true) => "Unpriced".into(),
                    _ => usage_dollars(m.cost_usd),
                },
                unpriced: log && m.unpriced(),
                share: match total > 0.0 && v > 0.0 {
                    true => percent(v / total),
                    false => String::new(),
                },
                tokens: match log {
                    true => usage_compact(m.tokens()),
                    false => "–".into(),
                },
                bar: (top > 0.0 && v > 0.0).then(|| v / top),
            }
        };
        models.iter().map(row).collect()
    }

    fn periods(&self) -> UsageTable {
        let agents = self.present_or_claude();
        let mut header = vec![if self.hourly() { "Hour" } else { "Day" }.to_string()];
        header.extend(agents.iter().map(|a| usage_agent_label(a)));
        header.extend(["Total".into(), "Tokens".into()]);
        let places = self.places().0.into_iter().rev().filter_map(|p| p.1);
        let shown = |p: &&Period| match self.hourly() {
            true => self.tokens_apply() && self.choice.agents_on,
            false => {
                let some = self.value(self.period_amount(p)) > 0.0;
                self.choice.provider == "all" || self.tokens_apply() && some
            }
        };
        let row = |p: &Period| {
            let when = if self.hourly() {
                hour_ms(&p.key).map(|ms| hour_text(self.clock, ms))
            } else {
                parse_day(&p.key).map(day_text)
            };
            let total = self.period_amount(p);
            let mut cells = vec![when.unwrap_or_else(|| p.key.clone())];
            cells.extend(agents.iter().map(|a| usage_dollars(p.of(a).cost_usd)));
            cells.push(usage_dollars(total.cost_usd));
            cells.push(usage_compact(total.total_tokens));
            plain(cells)
        };
        UsageTable {
            header,
            rows: places.filter(shown).map(row).collect(),
        }
    }
}

fn plain(cells: Vec<String>) -> UsageTableRow {
    UsageTableRow {
        cells,
        dimmed: false,
    }
}

fn table(header: &[&str], rows: Vec<UsageTableRow>) -> Option<UsageTable> {
    (!rows.is_empty()).then(|| UsageTable {
        header: header.iter().map(|h| h.to_string()).collect(),
        rows,
    })
}

fn projects(r: &Report) -> Option<UsageTable> {
    let row = |p: &Project| {
        plain(vec![
            p.name.clone(),
            p.threads.to_string(),
            p.messages.to_string(),
        ])
    };
    let rows = r.by_project.iter().map(row).collect();
    table(&["Project", "Threads", "Messages"], rows)
}

fn conversations(r: &Report) -> Option<UsageTable> {
    let row = |t: &Thread| {
        let tokens = super::usage_total_tokens(
            t.input_tokens,
            t.output_tokens,
            t.cache_read_tokens,
            t.cache_write_tokens,
        );
        UsageTableRow {
            cells: vec![
                t.title.clone(),
                t.runs.to_string(),
                usage_compact(tokens),
                usage_dollars(t.cost_usd),
            ],
            dimmed: t.deleted == Some(true),
        }
    };
    let rows = r.by_thread.iter().flatten().take(20).map(row).collect();
    table(&["Conversation", "Turns", "Tokens", "Cost"], rows)
}

/// The menu of the providers, by name.
fn providers(r: &Report) -> Vec<UsageProvider> {
    let mut ids: Vec<&String> = r.by_model.iter().map(|m| &m.provider).collect();
    ids.sort();
    ids.dedup();
    let one = |id: &String| {
        let log = |m: &Model| m.provider == *id && AGENTS.contains(&m.source.as_str());
        UsageProvider {
            label: match r.by_model.iter().any(log) {
                true => usage_agent_label(id),
                false => id.clone(),
            },
            id: id.clone(),
        }
    };
    ids.into_iter().map(one).collect()
}

fn footnotes(p: &Page) -> Vec<String> {
    let scan = p.r.agent_scan.as_ref().map(|s| {
        format!(
            "Scanned {} log files ({}), {} from cache. Costs are estimates from public list prices.",
            s.files_scanned,
            file_size(s.bytes_scanned),
            s.files_cached
        )
    });
    let utc = p
        .hourly()
        .then(|| "Past 24h covers the current UTC day.".to_string());
    scan.into_iter().chain(utc).collect()
}

fn figure(label: &str, value: String) -> UsageFigure {
    UsageFigure {
        label: label.into(),
        value,
    }
}

/// The page, from the last report. None: it cannot be read.
#[uniffi::export]
pub fn usage_report_view(
    report: &str,
    choice: UsageChoice,
    clock: LocalClock,
) -> Option<UsageReportView> {
    let r: Report = serde_json::from_str(report).ok()?;
    let p = Page::new(&r, &choice, clock);
    let models = p.models();
    let logs: Vec<&Model> = models.iter().copied().filter(|m| p.is_logged(m)).collect();
    let cost: f64 = logs.iter().map(|m| m.cost_usd).sum();
    let tokens: u64 = logs.iter().map(|m| m.tokens()).sum();
    let parts = sum4(logs.iter().map(|m| m.parts()));
    // What the reads of the cache would have cost as plain input.
    let priced = logs
        .iter()
        .filter(|m| m.rates.as_ref().is_some_and(|r| r.len() == 4));
    let savings = priced.map(|m| m.cache_read_tokens as f64 * (m.rate(0) - m.rate(2)) / 1e6);
    let sessions = r.agent_scan.as_ref();
    let sessions = sessions.map_or(0, |s| s.files_scanned + s.files_cached);
    let plural = if sessions == 1 { "" } else { "s" };
    let sessions = format!("{} session{plural}", grouped(sessions as i64));
    let all = choice.provider == "all";
    Some(UsageReportView {
        providers: providers(&r),
        total: p.text(if choice.tokens { tokens as f64 } else { cost }),
        sessions: match choice.tokens {
            true => sessions,
            false => format!("{sessions} · API estimate"),
        },
        agents: p.agents(&logs, cost, tokens),
        chart: p.chart(),
        note: if !choice.agents_on || p.allowed.is_empty() {
            UsageNote::AgentsOff
        } else if !p.tokens_apply() {
            UsageNote::NoTokens
        } else {
            UsageNote::Nothing
        },
        totals: vec![
            figure("Processed tokens", usage_compact(tokens)),
            figure("Cached input", usage_compact(parts[1])),
            figure("Uncached input", usage_compact(parts[0])),
            figure("Output", usage_compact(parts[3])),
            figure("Cache savings", usage_dollars(savings.sum())),
        ],
        types: (tokens > 0).then(|| match choice.tokens {
            true => token_types(parts),
            false => {
                let costs = sum4(logs.iter().map(|m| m.costs()));
                types("Cost by type", costs, usage_dollars)
            }
        }),
        models: p.model_rows(&models),
        periods: p.periods(),
        projects: all.then(|| projects(&r)).flatten(),
        conversations: all.then(|| conversations(&r)).flatten(),
        footnotes: footnotes(&p),
    })
}

/// A model of the page, by the id of its row.
#[uniffi::export]
pub fn usage_model_details(
    report: &str,
    choice: UsageChoice,
    id: &str,
) -> Option<UsageModelDetails> {
    let r: Report = serde_json::from_str(report).ok()?;
    let models = Page::new(&r, &choice, UTC).models();
    let m = models.iter().find(|m| m.id() == id)?;
    let total: f64 = models.iter().map(|m| m.cost_usd).sum();
    let (unpriced, tokens) = (m.unpriced(), m.tokens());
    let mut subtitle = usage_agent_label(&m.provider);
    if !unpriced && total > 0.0 {
        subtitle += &format!(" · {} of cost", percent(m.cost_usd / total));
    }
    let cost = match unpriced {
        true => "Unpriced".into(),
        false => usage_dollars(m.cost_usd),
    };
    let mut figures = vec![
        figure("Cost", cost),
        figure("Tokens", usage_compact(tokens)),
    ];
    if !unpriced && tokens > 0 {
        let per = m.cost_usd / tokens as f64 * 1e6;
        figures.push(figure("Per 1M tokens", usage_dollars(per)));
    }
    let input = m.input_tokens + m.cache_read_tokens + m.cache_write_tokens;
    if input > 0 {
        let hit = m.cache_read_tokens as f64 / input as f64;
        figures.push(figure("Cache hit", percent(hit)));
    }
    let costs = (!unpriced).then(|| types("Cost by type", m.costs(), usage_dollars));
    Some(UsageModelDetails {
        name: m.model.clone(),
        color: color(&m.provider),
        subtitle,
        figures,
        types: costs.into_iter().chain([token_types(m.parts())]).collect(),
        unpriced: unpriced.then(|| format!("{} tokens have no known price", usage_compact(tokens))),
    })
}

/// What the machine takes for a model without a price of the user, in dollars per million as the
/// fields show it: input, output, cache read, cache write.
#[uniffi::export]
pub fn usage_automatic_rates(report: Option<String>, model: &str) -> Vec<String> {
    let r: Option<Report> = report.and_then(|r| serde_json::from_str(&r).ok());
    let own = |m: &&Model| m.model == model && m.price_source.as_deref() == Some("automatic");
    let known = r.iter().flat_map(|r| &r.by_model).find(own);
    let rate = |i| known.map_or(0.0, |m| m.rate(i));
    (0..4).map(|i| format!("{:.2}", rate(i))).collect()
}
