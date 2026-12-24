//! The limits of the accounts (`UsageLimitsSetup.swift`, `UsageLimitRefill.swift`,
//! `SidebarLimitRing.swift`, `SidebarAccountBar.swift`): the cards of the Limits tab, the ring of
//! the account bar, the block of a thread. All read the same answer of `GET /api/usage/limits`.

use serde::Deserialize;
use serde_json::json;

use super::figures::capitalized;
use crate::logic::models::small::provider_color;
use crate::logic::plan::{CallPlan, is_ok};
use crate::logic::swift;

#[derive(Debug, Clone, Deserialize)]
struct Window {
    id: String,
    label: String,
    used_percent: f64,
    window_minutes: Option<i64>,
    resets_at_ms: Option<i64>,
}

#[derive(Debug, Clone, Deserialize)]
struct Credits {
    available_count: i64,
    next_expires_at_ms: Option<i64>,
    restores_percent: Option<i64>,
}

#[derive(Debug, Clone, Deserialize)]
struct Account {
    key: String,
    plan: Option<String>,
    windows: Vec<Window>,
    error: Option<String>,
    reset_credits: Option<Credits>,
}

#[derive(Debug, Clone, Deserialize)]
struct Pool {
    driver: String,
    key: Option<String>,
    label: String,
    accounts: Vec<Account>,
    accent_color: Option<String>,
    instance_id: Option<String>,
    same_account_as: Option<String>,
}

#[derive(Debug, Deserialize)]
struct Report {
    pools: Vec<Pool>,
    can_manage_providers: Option<bool>,
    refreshing: Option<bool>,
}

fn read(json: &str) -> Option<Report> {
    serde_json::from_str(json).ok()
}

/// "2h 14m", "3d 4h", "12m" from a time in milliseconds; less than a minute counts as one.
fn span(ms: i64) -> String {
    let m = ms / 60_000;
    let (d, h, m) = (m / 1440, m % 1440 / 60, m % 60);
    if d > 0 {
        format!("{d}d {h}h")
    } else if h > 0 {
        format!("{h}h {m}m")
    } else {
        format!("{}m", m.max(1))
    }
}

impl Window {
    fn remaining(&self) -> i64 {
        ((100.0 - self.used_percent).round() as i64).clamp(0, 100)
    }

    /// Part of the window that is left, in percent: the even pace.
    fn time_left(&self, now_ms: i64) -> Option<i64> {
        let minutes = self.window_minutes.filter(|m| *m > 0)?;
        let left = (self.resets_at_ms? - now_ms) as f64 / 60_000.0;
        Some(((left / minutes as f64 * 100.0).round() as i64).clamp(0, 100))
    }

    /// "2h 14m", "now".
    fn countdown(&self, now_ms: i64) -> Option<String> {
        // Whole seconds, as the clock of the Mac: half a second before the reset is "now".
        let s = (self.resets_at_ms? - now_ms) / 1000;
        Some(if s <= 0 { "now".into() } else { span(s * 1000) })
    }

    /// "↻ 2h 14m", "resets now".
    fn refill(&self, now_ms: i64) -> Option<String> {
        let ms = self.resets_at_ms? - now_ms;
        Some(if ms <= 0 {
            "resets now".into()
        } else {
            format!("↻ {}", span(ms))
        })
    }

    fn spoken(&self, name: &str, now_ms: i64) -> String {
        let mut text = format!("{name}: {}% left", self.remaining());
        if let Some(t) = self.time_left(now_ms) {
            text += &format!(", {t}% of the window left");
        }
        match self.countdown(now_ms).as_deref() {
            None => {}
            Some("now") => text += ", Resets now",
            Some(left) => text += &format!(", Resets in {left}"),
        }
        text
    }
}

impl Credits {
    fn expires_in(&self, now_ms: i64) -> Option<String> {
        let ms = self.next_expires_at_ms? - now_ms;
        (ms > 0).then(|| span(ms))
    }

    fn summary(&self, now_ms: i64) -> String {
        let n = self.available_count;
        if n == 0 {
            return "No reset credits banked".into();
        }
        let banked = format!("{n} reset credit{} banked", if n == 1 { "" } else { "s" });
        match self.expires_in(now_ms) {
            Some(left) => format!("{banked} · next expires in {left}"),
            None => banked,
        }
    }

    fn compact(&self, now_ms: i64) -> String {
        match (self.available_count, self.expires_in(now_ms)) {
            (0, _) => "No reset credits banked".into(),
            (n, Some(left)) => format!("{n} banked · expires in {left}"),
            (n, None) => format!("{n} banked"),
        }
    }
}

// ---- Reading ----

/// `fresh`: the machine reads the accounts again, without its cache.
#[uniffi::export]
pub fn usage_limits_plan(fresh: bool) -> CallPlan {
    CallPlan::get("/api/usage/limits")
        .maybe("fresh", fresh.then_some("1"))
        .seconds(60)
}

/// What an answer of `usage_limits_plan` is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LimitsAnswer {
    /// Keep the last report, and say that it was not refreshed.
    Failed,
    /// Show it and keep it on the disk; `empty`: remove the copy on the disk instead, or an old
    /// one would come back. `again`: the machine reads the accounts, ask again in 2 s.
    Report { empty: bool, again: bool },
}

/// `tries`: how many times it was asked again already, ten at most.
#[uniffi::export]
pub fn usage_limits_answer(status: u16, body: &str, tries: u32) -> LimitsAnswer {
    match read(body).filter(|_| status == 200) {
        None => LimitsAnswer::Failed,
        Some(r) => LimitsAnswer::Report {
            empty: r.pools.is_empty(),
            again: r.refreshing == Some(true) && tries < 10,
        },
    }
}

/// Name of the copy on the disk, for the address of the machine.
#[uniffi::export]
pub fn usage_limits_file(machine: &str) -> String {
    let key = |c: char| if c.is_alphanumeric() { c } else { '_' };
    let key: String = machine.to_lowercase().chars().map(key).collect();
    format!("usage-limits-{key}.json")
}

// ---- The Limits tab ----

/// One account in a window.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LimitBar {
    pub label: String,
    /// Percent.
    pub remaining: i64,
    /// Where an even use would be, in percent of the bar.
    pub pace: Option<i64>,
    pub countdown: Option<String>,
    /// 0xRRGGBB.
    pub accent: u32,
    /// The bar whose sign-in this one repeats.
    pub same_account_as: Option<String>,
    pub spoken: String,
}

/// One window (Session, Weekly) of the accounts of an agent.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LimitCard {
    pub id: String,
    pub label: String,
    /// Average of its accounts, in percent.
    pub left: i64,
    /// Whether they are used faster than an even pace.
    pub faster: Option<bool>,
    /// "+12%", what the next reset gives back.
    pub gain: Option<String>,
    /// "2h 14m", with `gain`.
    pub gain_in: Option<String>,
    pub bars: Vec<LimitBar>,
}

/// The banked resets of an account.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LimitCredits {
    pub account_key: String,
    pub restores_percent: Option<i64>,
    pub summary: String,
    /// "Use reset" shows.
    pub usable: bool,
}

/// The accounts of an agent.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LimitGroup {
    pub driver: String,
    pub label: String,
    /// Bars a line has room for, the same on every card.
    pub slots: u32,
    pub cards: Vec<LimitCard>,
    /// Accounts without figures, and why.
    pub notes: Vec<String>,
    pub credits: Vec<LimitCredits>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LimitsView {
    pub groups: Vec<LimitGroup>,
    /// This connection may use the banked resets.
    pub can_manage: bool,
}

fn driver_label(driver: &str) -> String {
    match driver {
        "claude" => "Claude".into(),
        "codex" => "Codex".into(),
        "antigravity" => "Antigravity".into(),
        "opencode" => "OpenCode".into(),
        "cursor" => "Grok Build".into(),
        "fondation-bot" => "Bots".into(),
        d => capitalized(d),
    }
}

fn accent(p: &Pool) -> u32 {
    let own = p.accent_color.clone().and_then(provider_color);
    own.unwrap_or(match p.driver.as_str() {
        "claude" => 0xD97757,
        "codex" => 0x8B8B8B,
        "antigravity" => 0x4C8BF5,
        // Bots are no vendor: a gray of their own, whatever vendor the bot calls.
        "fondation-bot" => 0xA1A1AA,
        _ => 0x10B981,
    })
}

struct Entry<'a> {
    window: &'a Window,
    bar: LimitBar,
}

fn card(id: String, label: String, entries: Vec<Entry>, now_ms: i64) -> LimitCard {
    // An account shown twice counts once.
    let own = || entries.iter().filter(|e| e.bar.same_account_as.is_none());
    let count = own().count();
    let mean = |sum: i64, n: usize| sum as f64 / n as f64;
    let left = match count {
        0 => 0.0,
        n => mean(own().map(|e| e.bar.remaining).sum(), n),
    };
    let pace: Vec<i64> = own().filter_map(|e| e.bar.pace).collect();
    let next = own()
        .filter(|e| e.window.resets_at_ms.is_some())
        .min_by_key(|e| e.window.resets_at_ms);
    let gain = next
        .map(|e| ((100 - e.bar.remaining) as f64 / count.max(1) as f64, e))
        .filter(|(gain, _)| *gain >= 0.5);
    LimitCard {
        id,
        label,
        left: left.round() as i64,
        faster: (!pace.is_empty()).then(|| left < mean(pace.iter().sum(), pace.len())),
        gain: gain
            .as_ref()
            .map(|(g, _)| format!("+{}%", g.round() as i64)),
        gain_in: gain.and_then(|(_, e)| e.window.countdown(now_ms)),
        bars: entries.into_iter().map(|e| e.bar).collect(),
    }
}

fn group(driver: &str, pools: &[&Pool], now_ms: i64) -> LimitGroup {
    let mut windows: Vec<(String, String, i64, Vec<Entry>)> = Vec::new();
    let mut notes: Vec<(&str, &str)> = Vec::new();
    let mut credits = Vec::new();
    for p in pools {
        if p.accounts.is_empty() {
            notes.push((&p.label, "No accounts reported."));
        }
        let same = p.same_account_as.as_ref();
        let same = same.and_then(|k| pools.iter().find(|o| o.key.as_ref() == Some(k)));
        for a in &p.accounts {
            if let (true, Some(e)) = (a.windows.is_empty(), &a.error) {
                notes.push((&p.label, e));
            }
            if let Some(c) = &a.reset_credits {
                credits.push(LimitCredits {
                    account_key: a.key.clone(),
                    restores_percent: c.restores_percent,
                    summary: c.summary(now_ms),
                    usable: c.available_count > 0,
                });
            }
            for w in &a.windows {
                let entry = Entry {
                    window: w,
                    bar: LimitBar {
                        label: p.label.clone(),
                        remaining: w.remaining(),
                        pace: w.time_left(now_ms),
                        countdown: w.countdown(now_ms),
                        accent: accent(p),
                        same_account_as: same.map(|o| o.label.clone()),
                        spoken: w.spoken(&format!("{} {}", p.label, w.label), now_ms),
                    },
                };
                match windows.iter_mut().find(|(id, ..)| *id == w.id) {
                    Some((.., entries)) => entries.push(entry),
                    None => {
                        let minutes = w.window_minutes.unwrap_or(i64::MAX);
                        windows.push((w.id.clone(), w.label.clone(), minutes, vec![entry]));
                    }
                }
            }
        }
    }
    // The short windows first; the others stay as they came.
    windows.sort_by_key(|(_, _, minutes, _)| *minutes);
    let alone = windows.is_empty() && notes.len() == 1;
    let note = |(pool, text): (&str, &str)| match alone {
        true => text.to_string(),
        false => format!("{pool}: {text}"),
    };
    LimitGroup {
        driver: driver.into(),
        label: driver_label(driver),
        slots: windows.iter().map(|w| w.3.len()).max().unwrap_or(1).max(2) as u32,
        notes: notes.into_iter().map(note).collect(),
        cards: windows
            .into_iter()
            .map(|(id, label, _, entries)| card(id, label, entries, now_ms))
            .collect(),
        credits,
    }
}

/// The page, from the last report. Ask again every 30 s for its countdowns.
#[uniffi::export]
pub fn usage_limits_view(report: &str, now_ms: i64) -> Option<LimitsView> {
    let r = read(report)?;
    let mut drivers: Vec<&str> = Vec::new();
    for p in &r.pools {
        if !drivers.contains(&p.driver.as_str()) {
            drivers.push(&p.driver);
        }
    }
    let of = |driver: &str| -> Vec<&Pool> {
        let pools = r.pools.iter();
        pools.filter(|p| p.driver == driver).collect()
    };
    Some(LimitsView {
        groups: drivers.iter().map(|d| group(d, &of(d), now_ms)).collect(),
        can_manage: r.can_manage_providers.unwrap_or(true),
    })
}

/// "Use reset", after the user confirmed.
#[uniffi::export]
pub fn usage_reset_plan(account_key: String) -> CallPlan {
    CallPlan::post(
        "/api/usage/limits/reset-credit",
        json!({ "account": account_key }),
    )
    .seconds(60)
}

/// What its answer says.
#[uniffi::export]
pub fn usage_reset_text(status: u16, body: &str) -> String {
    match (swift::trim(body), status) {
        (_, 0) => "Could not reach the environment.",
        ("", s) if is_ok(s) => "Reset applied.",
        ("", _) => "Could not use the reset credit.",
        (text, _) => text,
    }
    .into()
}

// ---- The ring and the menu of the account bar ----

/// Green under half, orange, red from 80 %. The ring of the phones has other steps
/// (`usage_level`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum GaugeBand {
    Low,
    Half,
    High,
}

fn band(used: i64) -> GaugeBand {
    match used {
        80.. => GaugeBand::High,
        50.. => GaugeBand::Half,
        _ => GaugeBand::Low,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GaugeWindow {
    pub label: String,
    /// "46% left".
    pub left: String,
    pub band: GaugeBand,
    /// "↻ 2h 10m".
    pub refill: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LimitGauge {
    /// "Claude · Max".
    pub title: String,
    pub used_percent: i64,
    pub band: GaugeBand,
    pub windows: Vec<GaugeWindow>,
    /// "Usage limit 54 percent used".
    pub spoken: String,
    /// "Session 46 percent left, Weekly 80 percent left".
    pub spoken_value: String,
}

/// The card of a provider: its own instance, else the first of the same agent.
fn pool_of<'a>(pools: &[&'a Pool], provider: &str) -> Option<&'a Pool> {
    let own = pools
        .iter()
        .find(|p| p.instance_id.as_deref() == Some(provider));
    let id = provider.to_lowercase();
    let same = || pools.iter().find(|p| id.contains(&p.driver.to_lowercase()));
    own.or_else(same).copied()
}

fn readable(p: &Pool) -> Option<&Account> {
    p.accounts
        .iter()
        .find(|a| a.error.is_none() && !a.windows.is_empty())
}

/// The ring: Claude first, else the first account that has figures. None: only its track.
#[uniffi::export]
pub fn usage_limit_gauge(report: &str, now_ms: i64) -> Option<LimitGauge> {
    let r = read(report)?;
    let mut pools: Vec<&Pool> = r
        .pools
        .iter()
        .filter(|p| p.same_account_as.is_none())
        .collect();
    if let Some(first) = pool_of(&pools, "claude-default") {
        pools.retain(|p| !std::ptr::eq(*p, first));
        pools.insert(0, first);
    }
    let (pool, account) = pools.iter().find_map(|p| Some((*p, readable(p)?)))?;
    let main = |w: &&Window| matches!(w.label.to_lowercase().as_str(), "session" | "weekly");
    let mut shown: Vec<&Window> = account.windows.iter().filter(main).collect();
    if shown.is_empty() {
        shown = account.windows.iter().collect();
    }
    let most = shown.iter().map(|w| w.used_percent).fold(0.0, f64::max);
    let used = (most.round() as i64).clamp(0, 100);
    let plan = account.plan.as_deref().map(swift::trim_spaces);
    let spoken = |w: &&Window| format!("{} {} percent left", w.label, w.remaining());
    Some(LimitGauge {
        title: match plan.filter(|p| !p.is_empty()) {
            Some(plan) => format!("{} · {plan}", pool.label),
            None => pool.label.clone(),
        },
        used_percent: used,
        band: band(used),
        spoken: format!("Usage limit {used} percent used"),
        spoken_value: shown.iter().map(spoken).collect::<Vec<_>>().join(", "),
        windows: shown
            .iter()
            .map(|w| GaugeWindow {
                label: w.label.clone(),
                left: format!("{}% left", w.remaining()),
                band: band(100 - w.remaining()),
                refill: w.refill(now_ms),
            })
            .collect(),
    })
}

/// The Usage row of the account menu.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LimitGlance {
    pub remaining: i64,
    /// "Claude: 46% left".
    pub text: String,
    /// Red below 15 % left, amber below 35 %.
    pub band: GaugeBand,
}

#[uniffi::export]
pub fn usage_limit_glance(report: &str) -> Option<LimitGlance> {
    let r = read(report)?;
    let own = r.pools.iter().filter(|p| p.same_account_as.is_none());
    let (pool, account) = own.into_iter().find_map(|p| Some((p, readable(p)?)))?;
    let remaining = account.windows.iter().map(Window::remaining).min()?;
    Some(LimitGlance {
        remaining,
        text: format!("{}: {remaining}% left", pool.label),
        band: match remaining {
            ..15 => GaugeBand::High,
            15..35 => GaugeBand::Half,
            _ => GaugeBand::Low,
        },
    })
}

// ---- The block of a thread ----

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadLimitRow {
    pub label: String,
    /// "46% left".
    pub left: String,
    pub refill: Option<String>,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ThreadLimits {
    /// The tightest window: "46% left", or "No limits reported".
    pub summary: String,
    /// Its part left, 0 to 1.
    pub fill: Option<f64>,
    pub rows: Vec<ThreadLimitRow>,
    /// "2 banked · expires in 3d 4h".
    pub credits: Option<String>,
}

/// The limits of the account a thread runs on. `report`: none before the first one.
#[uniffi::export]
pub fn usage_thread_limits(report: Option<String>, provider_id: &str, now_ms: i64) -> ThreadLimits {
    let report = report.and_then(|r| read(&r));
    let pools: Vec<&Pool> = report.iter().flat_map(|r| &r.pools).collect();
    let account = pool_of(&pools, provider_id).and_then(|p| p.accounts.first());
    let windows = account.map_or(&[][..], |a| &a.windows);
    let least = windows.iter().map(Window::remaining).min();
    let row = |w: &Window| ThreadLimitRow {
        label: w.label.clone(),
        left: format!("{}% left", w.remaining()),
        refill: w.refill(now_ms),
        spoken: w.spoken(&w.label, now_ms),
    };
    ThreadLimits {
        summary: least.map_or("No limits reported".into(), |n| format!("{n}% left")),
        fill: least.map(|n| n as f64 / 100.0),
        rows: windows.iter().map(row).collect(),
        credits: account
            .and_then(|a| a.reset_credits.as_ref())
            .filter(|c| c.available_count > 0 && !windows.is_empty())
            .map(|c| c.compact(now_ms)),
    }
}

/// What the app reads to show the limits of an agent, for the question before it does.
#[uniffi::export]
pub fn usage_access_text(provider_id: &str) -> String {
    let id = provider_id.to_lowercase();
    if id.contains("claude") {
        "Reads its session history, and its sign-in to match limits to your account and ask Anthropic for your reset credits."
    } else if id.contains("gemini") || id.contains("antigravity") {
        "Reads its conversation history, and its sign-in to ask Google for your limits."
    } else if id.contains("opencode") {
        "Reads its usage database, and its Go key to ask OpenCode for your Go limits."
    } else {
        "Reads its sign-in to check limits."
    }
    .into()
}
