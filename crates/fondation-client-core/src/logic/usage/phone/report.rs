//! The Cost and Tokens tabs of the usage page (`MobileUsage.swift`): from the answer of
//! `GET /api/usage` to the figures shown.

use std::collections::HashMap;

use serde::Deserialize;

use super::super::usage_compact;
use super::super::usage_thread_title;
use super::numbers::{percent, usage_usd};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum UsageMetric {
    Cost,
    Tokens,
}

/// First scan of the journals of the agents.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct UsageScan {
    pub files_done: u64,
    pub files_total: u64,
    /// 0 to 1.
    pub fraction: f64,
    /// Of the files, 0 to 100.
    pub percent: u32,
}

/// What an answer of `/api/usage` says about the next request.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum UsageReportState {
    /// No report yet: ask again after `wait_ms`.
    Scanning {
        scan: Option<UsageScan>,
        wait_ms: u32,
    },
    /// A report. With `wait_ms`, the machine computes a newer one: ask again after it.
    Ready {
        wait_ms: Option<u32>,
    },
    Unreadable,
}

/// A point of the chart: an hour or a day.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PhoneUsagePoint {
    pub label: String,
    pub value: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageTile {
    pub title: String,
    pub value: String,
    pub detail: Option<String>,
}

/// A part of a split bar, with the opacity of its color.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PhoneUsageSegment {
    pub label: String,
    pub value: f64,
    pub text: String,
    pub opacity: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageProviderRow {
    pub id: String,
    pub label: String,
    pub value: String,
    pub detail: String,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PhoneUsageModel {
    pub model: String,
    pub value: String,
    pub share: String,
    pub tokens: String,
    /// 0 to 1, for the bar.
    pub fraction: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageThreadRow {
    pub thread_id: String,
    pub title: String,
    pub detail: String,
    pub cost: String,
    pub deleted: bool,
}

/// A provider of the filter menu.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageProviderChoice {
    pub id: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PhoneUsageReport {
    pub total: String,
    /// "3 sessions · API estimate".
    pub caption: String,
    pub chart_title: String,
    pub points: Vec<PhoneUsagePoint>,
    pub providers: Vec<UsageProviderRow>,
    pub tiles: Vec<UsageTile>,
    pub by_type: Vec<PhoneUsageSegment>,
    /// Empty when no turn ran in a fast mode.
    pub by_speed: Vec<PhoneUsageSegment>,
    /// "$1.20 premium".
    pub speed_premium: String,
    pub models: Vec<PhoneUsageModel>,
    pub threads: Vec<UsageThreadRow>,
    /// All of them, hidden ones too, in the order of their id.
    pub provider_choices: Vec<UsageProviderChoice>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct Tokens {
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
}

impl Tokens {
    fn all(&self) -> u64 {
        [
            self.input_tokens,
            self.output_tokens,
            self.cache_read_tokens,
            self.cache_write_tokens,
        ]
        .into_iter()
        .fold(0, u64::saturating_add)
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct Totals {
    threads: u64,
    #[serde(flatten)]
    tokens: Tokens,
    cost_usd: f64,
    reasoning_tokens: Option<u64>,
    fast_cost_usd: Option<f64>,
    ultrafast_cost_usd: Option<f64>,
    speed_premium_usd: Option<f64>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct Period {
    #[serde(alias = "day")]
    hour: String,
    #[serde(flatten)]
    tokens: Tokens,
    cost_usd: f64,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct Model {
    model: String,
    provider: String,
    source: String,
    #[serde(flatten)]
    tokens: Tokens,
    cost_usd: f64,
    price_source: Option<String>,
    /// Input, output, cache read, cache write, in dollars per million tokens.
    rates: Option<Vec<f64>>,
}

impl Model {
    fn provider_id(&self) -> &str {
        if self.provider.is_empty() {
            &self.source
        } else {
            &self.provider
        }
    }

    fn rates(&self) -> Option<&[f64; 4]> {
        self.rates.as_deref()?.try_into().ok()
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct ThreadUse {
    thread_id: String,
    title: String,
    deleted: Option<bool>,
    runs: u64,
    #[serde(flatten)]
    tokens: Tokens,
    cost_usd: f64,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct AgentScan {
    files_scanned: u64,
    files_cached: u64,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct Progress {
    files_total: u64,
    files_done: u64,
    bytes_total: u64,
    bytes_done: u64,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct Report {
    totals: Totals,
    by_day: Vec<Period>,
    #[serde(default)]
    by_hour: Option<Vec<Period>>,
    by_model: Vec<Model>,
    #[serde(default)]
    by_thread: Option<Vec<ThreadUse>>,
    #[serde(default)]
    agent_scan: Option<AgentScan>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct Waiting {
    pending: Option<bool>,
    refreshing: Option<bool>,
    progress: Option<Progress>,
}

/// The machine is still reading: next question in 0.4 s.
const PENDING_MS: u32 = 400;
/// It computes the report again: 1.2 s.
const REFRESHING_MS: u32 = 1_200;

/// How to go on after an answer of `GET /api/usage` (status 200).
#[uniffi::export]
pub fn usage_report_state(json: &str) -> UsageReportState {
    let Ok(waiting) = serde_json::from_str::<Waiting>(json) else {
        return UsageReportState::Unreadable;
    };
    if waiting.pending == Some(true) {
        let scan = waiting.progress.filter(|p| p.files_total > 0).map(|p| {
            let files = p.files_done as f64 / p.files_total as f64;
            UsageScan {
                files_done: p.files_done,
                files_total: p.files_total,
                fraction: super::super::usage_scan_fraction(
                    p.bytes_done,
                    p.bytes_total,
                    p.files_done,
                    p.files_total,
                ),
                percent: (files.min(1.0) * 100.0).round() as u32,
            }
        });
        return UsageReportState::Scanning {
            scan,
            wait_ms: PENDING_MS,
        };
    }
    if serde_json::from_str::<Report>(json).is_err() {
        return UsageReportState::Unreadable;
    }
    UsageReportState::Ready {
        wait_ms: (waiting.refreshing == Some(true)).then_some(REFRESHING_MS),
    }
}

/// "Claude Code", "Codex"...; another id with a capital.
#[uniffi::export]
pub fn usage_provider_label(id: &str) -> String {
    match id.to_lowercase().as_str() {
        "claude" | "claudeagent" | "claude-code" | "anthropic" => "Claude Code".into(),
        "codex" | "openai" => "Codex".into(),
        "gemini" | "google" => "Gemini".into(),
        "fondation" => "Fondation".into(),
        _ => capital(id),
    }
}

pub(super) fn capital(s: &str) -> String {
    let mut chars = s.chars();
    chars.next().map_or_else(String::new, |c| {
        c.to_uppercase().collect::<String>() + chars.as_str()
    })
}

fn last(s: &str, n: usize) -> String {
    let skip = s.chars().count().saturating_sub(n);
    s.chars().skip(skip).collect()
}

fn plural(n: u64, one: &str) -> String {
    format!("{n} {one}{}", if n == 1 { "" } else { "s" })
}

struct Reader<'a> {
    report: &'a Report,
    cost: bool,
    hidden: &'a [String],
}

impl Reader<'_> {
    fn shown(&self, m: &Model) -> bool {
        !self.hidden.iter().any(|h| h == m.provider_id())
    }

    fn worth(&self, cost: f64, tokens: &Tokens) -> f64 {
        if self.cost { cost } else { tokens.all() as f64 }
    }

    fn text(&self, value: f64) -> String {
        if self.cost {
            usage_usd(value)
        } else {
            usage_compact(value.max(0.0) as u64)
        }
    }

    fn points(&self, hourly: bool) -> Vec<PhoneUsagePoint> {
        let (periods, chars, unit) = match &self.report.by_hour {
            Some(hours) if hourly => (hours, 2, "h"),
            _ => (&self.report.by_day, 5, ""),
        };
        periods
            .iter()
            .map(|p| PhoneUsagePoint {
                label: last(&p.hour, chars) + unit,
                value: self.worth(p.cost_usd, &p.tokens),
            })
            .collect()
    }

    fn providers(&self) -> Vec<UsageProviderRow> {
        let mut order: Vec<&str> = Vec::new();
        let mut sums: HashMap<&str, (f64, u64)> = HashMap::new();
        for m in self.report.by_model.iter().filter(|m| self.shown(m)) {
            let id = m.provider_id();
            let sum = sums.entry(id).or_insert_with(|| {
                order.push(id);
                (0.0, 0)
            });
            sum.0 += m.cost_usd;
            sum.1 = sum.1.saturating_add(m.tokens.all());
        }
        let mut rows: Vec<(&str, f64, u64)> = order
            .into_iter()
            .map(|id| (id, sums[id].0, sums[id].1))
            .filter(|r| r.1 > 0.0 || r.2 > 0)
            .collect();
        rows.sort_by(|a, b| {
            if self.cost {
                b.1.total_cmp(&a.1)
            } else {
                b.2.cmp(&a.2)
            }
        });
        let all_cost = rows.iter().map(|r| r.1).sum::<f64>().max(0.000_001);
        let all_tokens = (rows.iter().map(|r| r.2).sum::<u64>() as f64).max(1.0);
        rows.into_iter()
            .map(|(id, cost, tokens)| {
                let label = usage_provider_label(id);
                let count = usage_compact(tokens);
                let word = if tokens == 1 { "token" } else { "tokens" };
                if self.cost {
                    let share = percent(cost / all_cost);
                    UsageProviderRow {
                        id: id.into(),
                        value: usage_usd(cost),
                        detail: format!("{share} of cost · {count} {word}"),
                        spoken: format!(
                            "{label}, {}, {share} of cost, {count} tokens",
                            usage_usd(cost)
                        ),
                        label,
                    }
                } else {
                    let share = percent(tokens as f64 / all_tokens);
                    let cost = usage_usd(cost);
                    UsageProviderRow {
                        id: id.into(),
                        detail: format!("{share} of tokens · {cost}"),
                        spoken: format!("{label}, {count} tokens, {share} of tokens, {cost}"),
                        value: count,
                        label,
                    }
                }
            })
            .collect()
    }

    fn tiles(&self, hourly: bool) -> Vec<UsageTile> {
        let t = &self.report.totals;
        let processed = t.tokens.all();
        let savings: f64 = self
            .report
            .by_model
            .iter()
            .filter_map(|m| {
                let r = m.rates()?;
                Some(m.tokens.cache_read_tokens as f64 * (r[0] - r[2]) / 1e6)
            })
            .sum();
        let unpriced: u64 = self
            .report
            .by_model
            .iter()
            .filter(|m| m.price_source.as_deref() == Some("unpriced"))
            .map(|m| m.tokens.all())
            .sum();
        let periods = if hourly {
            self.report.by_hour.as_deref().unwrap_or_default()
        } else {
            &self.report.by_day
        };
        let active = periods.iter().filter(|p| p.tokens.all() > 0).count() as u64;
        let unit = if hourly { "hour" } else { "day" };
        let observed = t
            .tokens
            .cache_read_tokens
            .saturating_add(t.tokens.input_tokens);
        let cached = (observed > 0).then(|| {
            let share = t.tokens.cache_read_tokens as f64 / observed as f64;
            let share = if share * 100.0 > 99.9 && t.tokens.input_tokens > 0 {
                ">99.9%".into()
            } else {
                percent(share)
            };
            format!("{share} of observed input")
        });
        let tile = |title: &str, value: String, detail: Option<String>| UsageTile {
            title: title.into(),
            value,
            detail,
        };
        vec![
            tile(
                "Processed tokens",
                usage_compact(processed),
                (active > 0)
                    .then(|| format!("{} per active {unit}", usage_compact(processed / active))),
            ),
            tile(
                "Cache savings",
                usage_usd(savings),
                Some(if t.cost_usd > 0.0 {
                    format!("{:.1}x the raw cost", savings / t.cost_usd)
                } else {
                    "vs full input rates".into()
                }),
            ),
            tile(
                "Cached input",
                usage_compact(t.tokens.cache_read_tokens),
                cached,
            ),
            tile(
                "Uncached input",
                usage_compact(t.tokens.input_tokens),
                (t.tokens.cache_write_tokens > 0).then(|| {
                    format!(
                        "{} tokens written to cache",
                        usage_compact(t.tokens.cache_write_tokens)
                    )
                }),
            ),
            tile(
                "Output",
                usage_compact(t.tokens.output_tokens),
                Some(format!(
                    "incl. {} reasoning",
                    usage_compact(t.reasoning_tokens.unwrap_or(0))
                )),
            ),
            tile(
                "Unpriced",
                if processed == 0 {
                    "0%".into()
                } else {
                    percent(unpriced as f64 / processed as f64)
                },
                Some("of records, excluded from cost".into()),
            ),
        ]
    }

    fn segment(&self, label: &str, value: f64, opacity: f64) -> PhoneUsageSegment {
        PhoneUsageSegment {
            label: label.into(),
            text: self.text(value),
            value,
            opacity,
        }
    }

    fn by_type(&self) -> Vec<PhoneUsageSegment> {
        let t = &self.report.totals;
        if self.cost {
            let mut parts = [0.0; 4];
            for m in &self.report.by_model {
                let Some(r) = m.rates() else { continue };
                parts[0] += m.tokens.input_tokens as f64 * r[0] / 1e6;
                parts[1] += m.tokens.cache_read_tokens as f64 * r[2] / 1e6;
                parts[2] += m.tokens.cache_write_tokens as f64 * r[3] / 1e6;
                parts[3] += m.tokens.output_tokens as f64 * r[1] / 1e6;
            }
            let other = t.cost_usd - parts.iter().sum::<f64>();
            let mut out = vec![
                self.segment("Input", parts[0], 0.6),
                self.segment("Cache read", parts[1], 0.3),
                self.segment("Cache write", parts[2], 0.72),
                self.segment("Output", parts[3], 1.0),
            ];
            if other >= 0.005 {
                out.push(self.segment("Other", other, 0.45));
            }
            return out;
        }
        let k = &t.tokens;
        let mut out = vec![
            self.segment("Input", k.input_tokens as f64, 0.6),
            self.segment("Cache read", k.cache_read_tokens as f64, 0.3),
            self.segment("Cache write", k.cache_write_tokens as f64, 0.72),
        ];
        let thinking = t.reasoning_tokens.unwrap_or(0).min(k.output_tokens);
        if thinking > 0 {
            out.push(self.segment("Thinking", thinking as f64, 0.45));
            let rest = (k.output_tokens - thinking) as f64;
            out.push(self.segment("Other output", rest, 1.0));
        } else {
            out.push(self.segment("Output", k.output_tokens as f64, 1.0));
        }
        out
    }

    fn by_speed(&self) -> Vec<PhoneUsageSegment> {
        let t = &self.report.totals;
        let (fast, ultra) = (
            t.fast_cost_usd.unwrap_or(0.0),
            t.ultrafast_cost_usd.unwrap_or(0.0),
        );
        if !self.cost || fast + ultra <= 0.0 {
            return Vec::new();
        }
        [
            ("Standard", (t.cost_usd - fast - ultra).max(0.0), 0.35),
            ("Fast", fast, 0.7),
            ("Ultrafast", ultra, 1.0),
        ]
        .into_iter()
        .filter(|s| s.1 > 0.0)
        .map(|(label, value, opacity)| self.segment(label, value, opacity))
        .collect()
    }

    fn models(&self) -> Vec<PhoneUsageModel> {
        let mut models: Vec<&Model> = self
            .report
            .by_model
            .iter()
            .filter(|m| m.cost_usd > 0.0 || m.tokens.input_tokens > 0 || m.tokens.output_tokens > 0)
            .filter(|m| self.shown(m))
            .collect();
        models.sort_by(|a, b| {
            self.worth(b.cost_usd, &b.tokens)
                .total_cmp(&self.worth(a.cost_usd, &a.tokens))
        });
        let total = models
            .iter()
            .map(|m| self.worth(m.cost_usd, &m.tokens))
            .sum::<f64>()
            .max(0.000_001);
        let of = if self.cost { "cost" } else { "tokens" };
        models
            .into_iter()
            .map(|m| {
                let value = self.worth(m.cost_usd, &m.tokens);
                let unpriced = self.cost && m.price_source.as_deref() == Some("unpriced");
                PhoneUsageModel {
                    model: m.model.clone(),
                    value: if unpriced {
                        "Unpriced".into()
                    } else {
                        self.text(value)
                    },
                    share: format!("{} of {of}", percent(value / total)),
                    tokens: format!("{} tokens", usage_compact(m.tokens.all())),
                    fraction: value / total,
                }
            })
            .collect()
    }
}

/// The page for a report. `days`: 1 for the last 24 hours, shown by hour. `hidden`: ids of the
/// providers the filter leaves out. `None`: not a report.
#[uniffi::export]
pub fn phone_usage_report(
    json: &str,
    metric: UsageMetric,
    days: u32,
    hidden: Vec<String>,
) -> Option<PhoneUsageReport> {
    let report: Report = serde_json::from_str(json).ok()?;
    let cost = metric == UsageMetric::Cost;
    let hourly = days == 1;
    let r = Reader {
        report: &report,
        cost,
        hidden: &hidden,
    };
    let t = &report.totals;
    let sessions = report.agent_scan.as_ref().map_or(t.threads, |s| {
        s.files_scanned.saturating_add(s.files_cached)
    });
    let mut ids: Vec<&str> = report.by_model.iter().map(Model::provider_id).collect();
    ids.sort_unstable();
    ids.dedup();
    Some(PhoneUsageReport {
        total: r.text(r.worth(t.cost_usd, &t.tokens)),
        caption: plural(sessions, "session") + if cost { " · API estimate" } else { "" },
        chart_title: match (hourly, cost) {
            (true, true) => "Hourly cost",
            (true, false) => "Hourly processed tokens",
            (false, true) => "Daily cost",
            (false, false) => "Daily processed tokens",
        }
        .into(),
        points: r.points(hourly),
        providers: r.providers(),
        tiles: r.tiles(hourly),
        by_type: r.by_type(),
        by_speed: r.by_speed(),
        speed_premium: format!("{} premium", usage_usd(t.speed_premium_usd.unwrap_or(0.0))),
        models: r.models(),
        threads: report
            .by_thread
            .iter()
            .flatten()
            .take(20)
            .map(|t| UsageThreadRow {
                thread_id: t.thread_id.clone(),
                title: usage_thread_title(t.title.clone(), t.deleted),
                detail: format!(
                    "{} · {} tokens",
                    plural(t.runs, "turn"),
                    usage_compact(t.tokens.all())
                ),
                cost: usage_usd(t.cost_usd),
                deleted: t.deleted == Some(true),
            })
            .collect(),
        provider_choices: ids
            .into_iter()
            .map(|id| UsageProviderChoice {
                id: id.into(),
                label: usage_provider_label(id),
            })
            .collect(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn sample() -> String {
        json!({
            "since_ms": 0, "since_day": "2026-12-23",
            "totals": {"threads": 3, "messages": 9, "runs": 4, "lines_added": 0, "lines_removed": 0,
                "input_tokens": 1000, "output_tokens": 3000, "cache_read_tokens": 1_000_000,
                "cache_write_tokens": 2000, "cost_usd": 4.0, "reasoning_tokens": 1000,
                "fast_cost_usd": 1.0, "speed_premium_usd": 0.5},
            "by_day": [{"day": "2026-12-22", "cost_usd": 0.0},
                       {"day": "2026-12-23", "input_tokens": 10, "cost_usd": 4.0}],
            "by_hour": [{"hour": "2026-12-23T14", "output_tokens": 5, "cost_usd": 1.5}],
            "by_model": [
                {"model": "opus", "provider": "claude", "source": "x", "input_tokens": 1000, "output_tokens": 3000,
                 "cache_read_tokens": 1_000_000, "cache_write_tokens": 0, "cost_usd": 3.0,
                 "rates": [5.0, 25.0, 0.5, 6.25]},
                {"model": "gpt", "provider": "", "source": "codex", "input_tokens": 2000, "cost_usd": 1.0,
                 "price_source": "unpriced"}],
            "by_project": [],
            "by_thread": [{"thread_id": "t", "title": "Fix", "runs": 1, "input_tokens": 1500, "cost_usd": 2.0},
                          {"thread_id": "u", "title": "", "deleted": true, "runs": 2, "cost_usd": 0.0}],
            "agent_scan": {"files_scanned": 1, "files_cached": 0}
        })
        .to_string()
    }

    fn view(metric: UsageMetric, days: u32, hidden: &[&str]) -> PhoneUsageReport {
        let hidden = hidden.iter().map(|h| h.to_string()).collect();
        phone_usage_report(&sample(), metric, days, hidden).unwrap()
    }

    #[test]
    fn the_cost_page() {
        let v = view(UsageMetric::Cost, 30, &[]);
        assert_eq!(
            (v.total.as_str(), v.caption.as_str()),
            ("$4.00", "1 session · API estimate")
        );
        assert_eq!(v.chart_title, "Daily cost");
        assert_eq!(
            v.points[1],
            PhoneUsagePoint {
                label: "12-23".into(),
                value: 4.0
            }
        );
        assert_eq!(v.providers[0].detail, "75.0% of cost · 1M tokens");
        assert_eq!(v.providers[1].label, "Codex");
        assert_eq!(
            v.providers[1].spoken,
            "Codex, $1.00, 25.0% of cost, 2K tokens"
        );
        let types: Vec<_> = v
            .by_type
            .iter()
            .map(|s| (s.label.as_str(), s.text.as_str()))
            .collect();
        assert_eq!(
            types,
            [
                ("Input", "$0.00"),
                ("Cache read", "$0.50"),
                ("Cache write", "$0.00"),
                ("Output", "$0.08"),
                ("Other", "$3.42")
            ]
        );
        let speed: Vec<_> = v
            .by_speed
            .iter()
            .map(|s| (s.label.as_str(), s.value))
            .collect();
        assert_eq!(speed, [("Standard", 3.0), ("Fast", 1.0)]);
        assert_eq!(v.speed_premium, "$0.50 premium");
        assert_eq!(v.models[1].value, "Unpriced");
        assert_eq!(v.models[0].share, "75.0% of cost");
        assert_eq!(v.threads[0].detail, "1 turn · 1.5K tokens");
        assert!(v.threads[1].deleted && v.threads[1].title == "Deleted conversation");
    }

    #[test]
    fn the_tokens_page_by_hour() {
        let v = view(UsageMetric::Tokens, 1, &["claude"]);
        assert_eq!(
            (v.total.as_str(), v.caption.as_str()),
            ("1.01M", "1 session")
        );
        assert_eq!(
            v.points,
            [PhoneUsagePoint {
                label: "14h".into(),
                value: 5.0
            }]
        );
        // The filter hides a provider from the rows and keeps it in the menu.
        assert_eq!(v.providers.len(), 1);
        assert_eq!(v.models.len(), 1);
        assert_eq!(v.provider_choices.len(), 2);
        let types: Vec<_> = v.by_type.iter().map(|s| s.label.as_str()).collect();
        assert_eq!(
            types,
            [
                "Input",
                "Cache read",
                "Cache write",
                "Thinking",
                "Other output"
            ]
        );
        assert!(v.by_speed.is_empty());
    }

    #[test]
    fn the_totals() {
        let v = view(UsageMetric::Cost, 30, &[]);
        let details: Vec<_> = v.tiles.iter().map(|t| t.detail.clone().unwrap()).collect();
        assert_eq!(
            details,
            [
                "1.01M per active day",
                "1.1x the raw cost",
                ">99.9% of observed input",
                "2K tokens written to cache",
                "incl. 1K reasoning",
                "of records, excluded from cost"
            ]
        );
        assert_eq!(v.tiles[1].value, "$4.50");
        assert_eq!(v.tiles[5].value, "0.2%");
    }

    #[test]
    fn an_answer_says_when_to_ask_again() {
        let pending = json!({"pending": true, "progress": {"files_total": 200, "files_done": 50, "bytes_total": 100, "bytes_done": 40}});
        let UsageReportState::Scanning {
            scan: Some(s),
            wait_ms: 400,
        } = usage_report_state(&pending.to_string())
        else {
            panic!()
        };
        assert_eq!((s.percent, s.fraction), (25, 0.4));
        assert_eq!(
            usage_report_state(&sample()),
            UsageReportState::Ready { wait_ms: None }
        );
        let refreshing = sample().replacen('{', r#"{"refreshing":true,"#, 1);
        assert_eq!(
            usage_report_state(&refreshing),
            UsageReportState::Ready {
                wait_ms: Some(1200)
            }
        );
        assert_eq!(usage_report_state("nope"), UsageReportState::Unreadable);
        assert_eq!(usage_report_state("{}"), UsageReportState::Unreadable);
    }
}
