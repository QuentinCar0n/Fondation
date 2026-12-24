//! The usage limits (`MobileScreensUsageLimits.swift`, `MobileUsageRing.swift`): from the answer
//! of `GET /api/usage/limits` to the cards of the Limits tab, the page of one account, the ring of
//! the chats list and its page.

use std::collections::HashMap;

use serde::Deserialize;

use super::super::{
    UsageLevel, UsageWindow, effective_usage, most_constrained_window, usage_countdown,
    usage_issue, usage_issue_title, usage_level, usage_ring_label, usage_window_label,
};
use super::report::capital;
use crate::logic::clock::LocalClock;

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct LimitWindow {
    pub id: String,
    pub label: String,
    pub used_percent: f64,
    pub window_minutes: Option<i64>,
    pub resets_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PhoneLimitCredits {
    pub available_count: i64,
    pub next_expires_at_ms: Option<i64>,
    pub restores_percent: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct LimitAccount {
    pub key: String,
    pub label: String,
    pub plan: Option<String>,
    pub windows: Vec<LimitWindow>,
    pub observed_at_ms: i64,
    pub email: Option<String>,
    pub reset_credits: Option<PhoneLimitCredits>,
    /// Why the limits could not be read.
    pub error: Option<String>,
}

/// A provider account of the machine, or several accounts of one provider.
#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct LimitPool {
    pub driver: String,
    /// One for each card; the driver when the machine gives none.
    #[serde(default)]
    pub key: Option<String>,
    pub label: String,
    pub accounts: Vec<LimitAccount>,
    pub accent_color: Option<String>,
    pub font_design: Option<String>,
    pub font_weight: Option<String>,
}

impl LimitPool {
    fn id(&self) -> &str {
        self.key.as_deref().unwrap_or(&self.driver)
    }

    /// The account when there are several, else the card.
    fn name<'a>(&'a self, account: &'a LimitAccount) -> &'a str {
        if self.accounts.len() > 1 {
            &account.label
        } else {
            &self.label
        }
    }
}

/// The answer, read. An answer that does not decode is an error to show, not an empty list.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageLimits {
    pub pools: Vec<LimitPool>,
    pub can_manage_providers: bool,
    pub observed_at_ms: Option<i64>,
}

#[derive(Deserialize)]
struct Answer {
    pools: Vec<LimitPool>,
    can_manage_providers: Option<bool>,
    observed_at_ms: Option<i64>,
}

#[uniffi::export]
pub fn usage_limits(json: &str) -> Option<UsageLimits> {
    let a: Answer = serde_json::from_str(json).ok()?;
    Some(UsageLimits {
        pools: a.pools,
        can_manage_providers: a.can_manage_providers.unwrap_or(true),
        observed_at_ms: a.observed_at_ms,
    })
}

/// "10:02" today, "Tue 10:02" within 6 days, "Dec 18, 10:02" further: a countdown never stands
/// alone.
#[uniffi::export]
pub fn exact_time(at_ms: i64, clock: LocalClock) -> String {
    let time = clock.time(at_ms);
    if clock.day(at_ms) == clock.today() {
        time
    } else if at_ms - clock.now_ms < 6 * 86_400_000 {
        format!("{} {time}", clock.weekday(at_ms))
    } else {
        format!("{}, {time}", clock.month_day(at_ms))
    }
}

/// Whole seconds to an instant, cut towards zero as Swift does.
fn seconds_to(at_ms: i64, clock: LocalClock) -> i64 {
    (at_ms - clock.now_ms) / 1000
}

fn parts(s: i64) -> (i64, i64, i64) {
    (s / 86_400, s % 86_400 / 3600, s % 3600 / 60)
}

fn duration(s: i64) -> String {
    let (d, h, m) = parts(s);
    if d > 0 {
        format!("{d}d {h}h")
    } else if h > 0 {
        format!("{h}h {m}m")
    } else {
        format!("{}m", m.max(1))
    }
}

impl LimitWindow {
    fn remaining(&self) -> i64 {
        (100.0 - self.used_percent).round().clamp(0.0, 100.0) as i64
    }

    fn used(&self) -> i64 {
        100 - self.remaining()
    }

    /// Share of the window still to come, 0 to 100.
    fn time_left(&self, clock: LocalClock) -> Option<i64> {
        let minutes = self.window_minutes.filter(|m| *m > 0)?;
        let left = (self.resets_at_ms? - clock.now_ms) as f64 / 1000.0;
        let share = left / (minutes as f64 * 60.0) * 100.0;
        Some(share.round().clamp(0.0, 100.0) as i64)
    }

    fn reset_text(&self, clock: LocalClock) -> Option<String> {
        let at = self.resets_at_ms?;
        let s = seconds_to(at, clock);
        Some(if s <= 0 {
            "Resets now".into()
        } else {
            format!("Resets in {} · {}", duration(s), exact_time(at, clock))
        })
    }
}

/// One account in a card of the Limits tab.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PhoneLimitBar {
    pub pool: String,
    pub account: String,
    pub window: String,
    pub name: String,
    /// 0 to 100, left or used.
    pub percent: i64,
    /// 0 to 1, from the left: what is left, or what is used.
    pub fill: f64,
    /// Where an even pace would be, 0 to 1. `None`: not known.
    pub pace: Option<f64>,
    /// "2h 14m", "now".
    pub countdown: Option<String>,
    /// 0xRRGGBB; `None`: the green of the theme.
    pub color: Option<u32>,
    pub font_design: Option<String>,
    pub font_weight: Option<String>,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PhoneLimitCard {
    pub id: String,
    pub label: String,
    /// Mean of the accounts, left or used.
    pub percent: i64,
    /// Quota goes faster than time. `None`: not known.
    pub faster: Option<bool>,
    pub bars: Vec<PhoneLimitBar>,
    /// When the pool gets something back.
    pub reset: Option<String>,
}

/// Cards of one provider.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PhoneLimitGroup {
    pub driver: String,
    pub label: String,
    pub cards: Vec<PhoneLimitCard>,
    /// Accounts without limits, one card each.
    pub notes: Vec<String>,
}

fn driver_label(driver: &str) -> String {
    match driver {
        "claude" => "Claude".into(),
        "codex" => "Codex".into(),
        "antigravity" => "Antigravity".into(),
        "opencode" => "OpenCode".into(),
        "cursor" => "Grok Build".into(),
        "fondation-bot" => "Bots".into(),
        other => capital(other),
    }
}

/// Color of a pool: the one of the account, else the one of its provider.
fn color(pool: &LimitPool) -> Option<u32> {
    let own = pool.accent_color.as_deref().and_then(|c| {
        let hex = c.trim().trim_start_matches('#');
        (hex.len() == 6)
            .then(|| u32::from_str_radix(hex, 16).ok())
            .flatten()
    });
    own.or(match pool.driver.as_str() {
        "claude" => Some(0xD97757),
        "codex" => Some(0x8B8B8B),
        "antigravity" => Some(0x4C8BF5),
        "fondation-bot" => Some(0xA1A1AA),
        _ => None,
    })
}

/// The next account of a pool that gets quota back, as a share of the pool.
fn refill(windows: &[&LimitWindow], clock: LocalClock) -> Option<String> {
    let next = windows
        .iter()
        .filter(|w| w.resets_at_ms.unwrap_or(0) > clock.now_ms && w.used() > 0)
        .min_by_key(|w| w.resets_at_ms)?;
    let percent = (next.used() as f64 / windows.len() as f64).round() as i64;
    if percent <= 0 {
        return None;
    }
    let at = next.resets_at_ms?;
    let s = seconds_to(at, clock);
    Some(if s < 60 {
        format!("↻ +{percent}% Resets momentarily")
    } else {
        format!(
            "↻ +{percent}% in {} · {}",
            duration(s),
            exact_time(at, clock)
        )
    })
}

type Entry<'a> = (&'a LimitPool, &'a LimitAccount, &'a LimitWindow);

fn bar(
    index: usize,
    (pool, account, w): Entry,
    show_used: bool,
    clock: LocalClock,
) -> PhoneLimitBar {
    let time_left = w.time_left(clock);
    let side = |left: i64| if show_used { 100 - left } else { left };
    let percent = side(w.remaining());
    let name = pool.name(account);
    let mut spoken = vec![
        format!("Segment {}", index + 1),
        name.to_string(),
        format!("{percent}% {}", if show_used { "used" } else { "left" }),
    ];
    if let Some(left) = time_left {
        spoken.push(format!("{left}% of the window left"));
    }
    spoken.extend(w.reset_text(clock));
    match account
        .reset_credits
        .as_ref()
        .map_or(0, |c| c.available_count)
    {
        ..=0 => {}
        1 => spoken.push("1 reset credit banked".into()),
        n => spoken.push(format!("{n} reset credits banked")),
    }
    PhoneLimitBar {
        pool: pool.id().into(),
        account: account.key.clone(),
        window: w.id.clone(),
        name: name.into(),
        percent,
        fill: percent as f64 / 100.0,
        pace: time_left.map(|left| side(left) as f64 / 100.0),
        countdown: w.resets_at_ms.map(|at| match seconds_to(at, clock) {
            ..=0 => "now".into(),
            s => duration(s),
        }),
        color: color(pool),
        font_design: pool.font_design.clone(),
        font_weight: pool.font_weight.clone(),
        spoken: spoken.join(", "),
    }
}

fn card(id: &str, entries: &[Entry], show_used: bool, clock: LocalClock) -> PhoneLimitCard {
    let mean = |values: &[i64]| values.iter().sum::<i64>() as f64 / values.len() as f64;
    let left = mean(&entries.iter().map(|e| e.2.remaining()).collect::<Vec<_>>());
    let pace: Vec<i64> = entries
        .iter()
        .filter_map(|e| e.2.time_left(clock))
        .collect();
    let windows: Vec<&LimitWindow> = entries.iter().map(|e| e.2).collect();
    PhoneLimitCard {
        id: id.into(),
        label: windows[0].label.clone(),
        percent: if show_used { 100.0 - left } else { left }.round() as i64,
        faster: (!pace.is_empty()).then(|| left < mean(&pace)),
        bars: entries
            .iter()
            .enumerate()
            .map(|(i, e)| bar(i, *e, show_used, clock))
            .collect(),
        reset: match windows[..] {
            [one] => one.reset_text(clock),
            _ => refill(&windows, clock),
        },
    }
}

/// The Limits tab: one group for each provider in the order of the answer, one card for each
/// window, the shortest first.
#[uniffi::export]
pub fn usage_limit_groups(
    limits: &UsageLimits,
    show_used: bool,
    clock: LocalClock,
) -> Vec<PhoneLimitGroup> {
    let mut drivers: Vec<&str> = Vec::new();
    for p in &limits.pools {
        if !drivers.contains(&p.driver.as_str()) {
            drivers.push(&p.driver);
        }
    }
    drivers
        .into_iter()
        .map(|driver| {
            let mut order: Vec<&str> = Vec::new();
            let mut entries: HashMap<&str, Vec<Entry>> = HashMap::new();
            let mut notes: Vec<(&str, &str)> = Vec::new();
            for p in limits.pools.iter().filter(|p| p.driver == driver) {
                if p.accounts.is_empty() {
                    notes.push((&p.label, "No accounts reported."));
                }
                for a in &p.accounts {
                    if a.windows.is_empty() {
                        let why = a.error.as_deref().unwrap_or("No limits reported.");
                        notes.push((&p.label, why));
                    }
                    for w in &a.windows {
                        entries
                            .entry(&w.id)
                            .or_insert_with(|| {
                                order.push(&w.id);
                                Vec::new()
                            })
                            .push((p, a, w));
                    }
                }
            }
            // Stable: the order of the answer on a tie.
            order.sort_by_key(|id| entries[id][0].2.window_minutes.unwrap_or(i64::MAX));
            let alone = order.is_empty() && notes.len() == 1;
            PhoneLimitGroup {
                driver: driver.into(),
                label: driver_label(driver),
                cards: order
                    .iter()
                    .map(|id| card(id, &entries[id], show_used, clock))
                    .collect(),
                notes: notes
                    .into_iter()
                    .map(|(label, text)| {
                        if alone {
                            text.into()
                        } else {
                            format!("{label}: {text}")
                        }
                    })
                    .collect(),
            }
        })
        .collect()
}

/// A window on the page of an account.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AccountWindow {
    pub id: String,
    pub label: String,
    /// "42% left".
    pub value: String,
    pub reset: Option<String>,
    /// "Even pace: 60% left by now".
    pub pace: Option<String>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AccountCredits {
    pub summary: String,
    /// "Restores 50% of the pool".
    pub restores: Option<String>,
    pub can_use: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LimitAccountPage {
    pub account: String,
    pub title: String,
    pub font_design: Option<String>,
    pub font_weight: Option<String>,
    /// Address, or name of the account: shown as dots first.
    pub address: String,
    /// The window that was tapped comes first.
    pub windows: Vec<AccountWindow>,
    /// "Anthropic usage API".
    pub source: String,
    pub observed_at_ms: i64,
    pub credits: Option<AccountCredits>,
    /// Said in place of the button.
    pub cannot_manage: bool,
}

fn credits(c: &PhoneLimitCredits, clock: LocalClock) -> AccountCredits {
    let noun = if c.available_count == 1 {
        "reset credit"
    } else {
        "reset credits"
    };
    let summary = match (c.available_count, c.next_expires_at_ms) {
        (0, _) => "No reset credits banked".into(),
        (n, None) => format!("{n} {noun} banked"),
        (n, Some(at)) => {
            let (d, h, _) = parts(seconds_to(at, clock).max(0));
            let left = if d > 0 {
                format!("{d}d {h}h")
            } else {
                format!("{}h", h.max(1))
            };
            format!(
                "{n} {noun} banked · next expires in {left}, {}",
                exact_time(at, clock)
            )
        }
    };
    AccountCredits {
        summary,
        restores: c
            .restores_percent
            .map(|p| format!("Restores {p}% of the pool")),
        can_use: c.available_count > 0,
    }
}

/// The page of the account behind a bar. `None`: it no longer reports limits.
#[uniffi::export]
pub fn usage_limit_account(
    limits: &UsageLimits,
    pool: &str,
    account: &str,
    window: &str,
    show_used: bool,
    clock: LocalClock,
) -> Option<LimitAccountPage> {
    let p = limits.pools.iter().find(|p| p.id() == pool)?;
    let a = p.accounts.iter().find(|a| a.key == account)?;
    let mut windows: Vec<&LimitWindow> = a.windows.iter().collect();
    windows.sort_by_key(|w| w.id != window);
    let word = if show_used { "used" } else { "left" };
    let side = |left: i64| if show_used { 100 - left } else { left };
    Some(LimitAccountPage {
        account: a.key.clone(),
        title: p.label.clone(),
        font_design: p.font_design.clone(),
        font_weight: p.font_weight.clone(),
        address: a
            .email
            .clone()
            .filter(|e| !e.is_empty())
            .unwrap_or_else(|| a.label.clone()),
        windows: windows
            .into_iter()
            .map(|w| AccountWindow {
                id: w.id.clone(),
                label: w.label.clone(),
                value: format!("{}% {word}", side(w.remaining())),
                reset: w.reset_text(clock),
                pace: w
                    .time_left(clock)
                    .map(|left| format!("Even pace: {}% {word} by now", side(left))),
            })
            .collect(),
        source: match p.driver.as_str() {
            "claude" => "Anthropic usage API",
            "codex" => "Codex app server",
            "antigravity" => "Antigravity CLI",
            _ => "Provider",
        }
        .into(),
        observed_at_ms: a.observed_at_ms,
        credits: a.reset_credits.as_ref().map(|c| credits(c, clock)),
        cannot_manage: !limits.can_manage_providers,
    })
}

/// The ring of the chats list.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageRing {
    /// `None`: nothing reported, an empty ring.
    pub used_percent: Option<f64>,
    pub level: UsageLevel,
    pub spoken: String,
}

const BOTS: &str = "fondation-bot";

fn spoken_window(w: &LimitWindow) -> String {
    if w.window_minutes == Some(300) {
        return "5-hour".into();
    }
    let s = w.label.replace(" · ", " ");
    let mut chars = s.chars();
    chars.next().map_or_else(String::new, |c| {
        c.to_lowercase().collect::<String>() + chars.as_str()
    })
}

#[uniffi::export]
pub fn usage_ring(limits: Option<UsageLimits>, now_ms: i64) -> UsageRing {
    let pools = limits.map(|l| l.pools).unwrap_or_default();
    let all: Vec<Entry> = pools
        .iter()
        .filter(|p| p.driver != BOTS)
        .flat_map(|p| p.accounts.iter().map(move |a| (p, a)))
        .flat_map(|(p, a)| a.windows.iter().map(move |w| (p, a, w)))
        .collect();
    let candidates = all
        .iter()
        .map(|(p, a, w)| UsageWindow {
            id: format!("{}/{}/{}", p.id(), a.key, w.id),
            used_percent: w.used_percent,
            resets_at_ms: w.resets_at_ms,
        })
        .collect();
    let Some((p, a, w)) =
        most_constrained_window(candidates, now_ms).and_then(|i| all.get(i as usize))
    else {
        return UsageRing {
            used_percent: None,
            level: UsageLevel::Normal,
            spoken: usage_ring_label(None, None, None),
        };
    };
    let used = effective_usage(w.used_percent, w.resets_at_ms, now_ms);
    UsageRing {
        used_percent: Some(used),
        level: usage_level(used),
        spoken: usage_ring_label(Some(used), Some(p.name(a).into()), Some(spoken_window(w))),
    }
}

/// A window on the page the ring opens.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsagePageWindow {
    pub id: String,
    pub label: String,
    /// "5-hour window".
    pub span: Option<String>,
    pub used_percent: f64,
    pub level: UsageLevel,
    /// "Resets in 2h 14m · 10:02".
    pub reset: Option<String>,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsagePageAccount {
    pub key: String,
    /// Its name, when the card has several accounts.
    pub name: Option<String>,
    /// Title of what is wrong, when there is no window.
    pub issue: Option<String>,
    pub issue_detail: Option<String>,
    pub windows: Vec<UsagePageWindow>,
    pub plan: Option<String>,
    pub email: Option<String>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsagePageSection {
    pub id: String,
    pub driver: String,
    pub label: String,
    pub color: Option<u32>,
    pub font_design: Option<String>,
    pub font_weight: Option<String>,
    pub accounts: Vec<UsagePageAccount>,
}

/// The page the ring opens: one section for each card, without the bots.
#[uniffi::export]
pub fn usage_page_sections(limits: &UsageLimits, clock: LocalClock) -> Vec<UsagePageSection> {
    let window = |w: &LimitWindow| {
        let used = effective_usage(w.used_percent, w.resets_at_ms, clock.now_ms);
        let span = usage_window_label(w.window_minutes);
        let reset =
            w.resets_at_ms.map(
                |at| match usage_countdown(Some(at), clock.now_ms).as_deref() {
                    Some("now") | None => "Resetting now".into(),
                    Some(left) => format!("Resets in {left} · {}", exact_time(at, clock)),
                },
            );
        let percent = format!("{}% used", used.round() as i64);
        UsagePageWindow {
            id: w.id.clone(),
            label: w.label.clone(),
            used_percent: used,
            level: usage_level(used),
            spoken: [
                Some(w.label.clone()),
                span.clone(),
                Some(percent),
                reset.clone(),
            ]
            .into_iter()
            .flatten()
            .collect::<Vec<_>>()
            .join(", "),
            span,
            reset,
        }
    };
    let filled = |s: &Option<String>| s.clone().filter(|s| !s.is_empty());
    limits
        .pools
        .iter()
        .filter(|p| p.driver != BOTS)
        .map(|p| UsagePageSection {
            id: p.id().into(),
            driver: p.driver.clone(),
            label: p.label.clone(),
            color: color(p),
            font_design: p.font_design.clone(),
            font_weight: p.font_weight.clone(),
            accounts: p
                .accounts
                .iter()
                .map(|a| {
                    let issue = a
                        .windows
                        .is_empty()
                        .then(|| usage_issue_title(usage_issue(a.error.clone())));
                    UsagePageAccount {
                        key: a.key.clone(),
                        name: (p.accounts.len() > 1).then(|| a.label.clone()),
                        issue_detail: filled(&a.error)
                            .filter(|e| issue.is_some() && Some(e) != issue.as_ref()),
                        issue,
                        windows: a.windows.iter().map(window).collect(),
                        plan: filled(&a.plan),
                        email: filled(&a.email),
                    }
                })
                .collect(),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::clock::utc;
    use serde_json::{Value, json};

    /// Wednesday 2026-12-23, 10:00.
    fn clock() -> LocalClock {
        LocalClock {
            hour24: true,
            ..utc(2026, 12, 23, 10, 0)
        }
    }

    fn win(id: &str, label: &str, used: f64, minutes: i64, reset_in_min: i64) -> Value {
        json!({"id": id, "label": label, "used_percent": used, "window_minutes": minutes,
            "resets_at_ms": clock().now_ms + reset_in_min * 60_000})
    }

    fn limits(pools: Value) -> UsageLimits {
        usage_limits(&json!({"pools": pools}).to_string()).unwrap()
    }

    fn sample() -> UsageLimits {
        limits(json!([
            {"driver": "claude", "key": "one", "label": "Claude", "accounts": [
                {"key": "a", "label": "Claude", "plan": "Max", "email": "me@example.com", "observed_at_ms": 5,
                 "windows": [win("week", "Weekly", 58.0, 10080, 4520), win("five", "Session", 34.0, 300, 134)],
                 "reset_credits": {"available_count": 1, "next_expires_at_ms": clock().now_ms + 30 * 60_000, "restores_percent": 50}}]},
            {"driver": "claude", "key": "team", "label": "Team", "accent_color": "#C2410C", "accounts": [
                {"key": "b", "label": "Team", "observed_at_ms": 5, "windows": [win("five", "Session", 82.0, 300, 47)]}]},
            {"driver": "claude", "key": "work", "label": "Work", "accounts": [
                {"key": "c", "label": "Work", "observed_at_ms": 5, "windows": [], "error": "Sign in to Claude Code to see limits."}]},
            {"driver": "fondation-bot", "label": "Bot", "accounts": [
                {"key": "d", "label": "Bot", "observed_at_ms": 5, "windows": [win("day", "Daily", 100.0, 1440, 1)]}]}
        ]))
    }

    #[test]
    fn cards_group_the_accounts_of_a_window() {
        let g = usage_limit_groups(&sample(), false, clock());
        assert_eq!(g.len(), 2);
        assert_eq!(
            (g[0].label.as_str(), g[1].label.as_str()),
            ("Claude", "Bots")
        );
        let labels: Vec<_> = g[0].cards.iter().map(|c| c.label.as_str()).collect();
        assert_eq!(labels, ["Session", "Weekly"]);
        let session = &g[0].cards[0];
        // 66 and 18 left: 42; 45 and 16 percent of the time left: slower than time.
        assert_eq!((session.percent, session.faster), (42, Some(false)));
        assert_eq!(session.reset.as_deref(), Some("↻ +41% in 47m · 10:47"));
        assert_eq!(session.bars[1].color, Some(0xC2410C));
        assert_eq!(session.bars[0].countdown.as_deref(), Some("2h 14m"));
        assert_eq!(
            session.bars[0].spoken,
            "Segment 1, Claude, 66% left, 45% of the window left, Resets in 2h 14m · 12:14, 1 reset credit banked"
        );
        let week = &g[0].cards[1];
        assert_eq!((week.percent, week.faster), (42, Some(true)));
        assert_eq!(week.reset.as_deref(), Some("Resets in 3d 3h · Sat 13:20"));
        assert_eq!(g[0].notes, ["Work: Sign in to Claude Code to see limits."]);
        let used = usage_limit_groups(&sample(), true, clock());
        assert_eq!(used[0].cards[0].percent, 58);
        assert_eq!(
            (
                used[0].cards[0].bars[0].percent,
                used[0].cards[0].bars[0].pace
            ),
            (34, Some(0.55))
        );
        // The time that is left is said as it is, also when the bars show what is used.
        assert!(
            used[0].cards[0].bars[0]
                .spoken
                .contains("45% of the window left")
        );
    }

    #[test]
    fn a_note_alone_has_no_name() {
        let l = limits(json!([{"driver": "acme", "label": "Acme", "accounts": []}]));
        let g = usage_limit_groups(&l, false, clock());
        assert_eq!(
            (g[0].label.as_str(), g[0].notes[0].as_str()),
            ("Acme", "No accounts reported.")
        );
    }

    #[test]
    fn the_page_of_an_account() {
        let page = |w| usage_limit_account(&sample(), "one", "a", w, false, clock()).unwrap();
        let p = page("week");
        assert_eq!(p.windows[0].id, "week");
        assert_eq!(p.windows[0].value, "42% left");
        assert_eq!(
            p.windows[0].pace.as_deref(),
            Some("Even pace: 45% left by now")
        );
        assert_eq!(page("five").windows[0].id, "five");
        assert_eq!(
            (p.address.as_str(), p.source.as_str()),
            ("me@example.com", "Anthropic usage API")
        );
        let c = p.credits.unwrap();
        assert_eq!(
            c.summary,
            "1 reset credit banked · next expires in 1h, 10:30"
        );
        assert_eq!(c.restores.as_deref(), Some("Restores 50% of the pool"));
        assert!(c.can_use && !p.cannot_manage);
        assert!(usage_limit_account(&sample(), "one", "gone", "", false, clock()).is_none());
    }

    #[test]
    fn the_ring_shows_the_tightest_window_without_the_bots() {
        let r = usage_ring(Some(sample()), clock().now_ms);
        assert_eq!((r.used_percent, r.level), (Some(82.0), UsageLevel::Warning));
        assert_eq!(r.spoken, "Usage, 82% of Team 5-hour limit used");
        assert_eq!(usage_ring(None, 0).spoken, "Usage, no limits reported");
        // A window whose reset has passed counts for nothing.
        let r = usage_ring(Some(sample()), clock().now_ms + 60 * 60_000);
        assert_eq!(r.spoken, "Usage, 58% of Claude weekly limit used");
    }

    #[test]
    fn the_page_of_the_ring() {
        let s = usage_page_sections(&sample(), clock());
        assert_eq!(s.len(), 3);
        let w = &s[0].accounts[0].windows[0];
        assert_eq!(
            w.spoken,
            "Weekly, 7-day window, 58% used, Resets in 3d 3h · Sat 13:20"
        );
        let bad = &s[2].accounts[0];
        assert_eq!(bad.issue.as_deref(), Some("Not signed in"));
        assert!(bad.issue_detail.is_some() && s[0].accounts[0].issue.is_none());
        let later = LocalClock {
            now_ms: clock().now_ms + 60 * 60_000,
            ..clock()
        };
        let w = &usage_page_sections(&sample(), later)[1].accounts[0].windows[0];
        assert_eq!(
            (w.used_percent, w.reset.as_deref()),
            (0.0, Some("Resetting now"))
        );
    }

    #[test]
    fn a_time_says_its_day_when_it_is_not_today() {
        let at = |min: i64| exact_time(clock().now_ms + min * 60_000, clock());
        assert_eq!(at(2), "10:02");
        assert_eq!(at(1440), "Thu 10:00");
        assert_eq!(at(7 * 1440), "Dec 30, 10:00");
        assert!(usage_limits(r#"{"nope":1}"#).is_none());
    }
}
