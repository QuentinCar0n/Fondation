//! The day of a bot in numbers and sentences (`BotDayDigest.swift`, `BotDayText.swift`,
//! `BotGlanceCard.swift`, `BotWorkCard.swift`): the same on every device.

use super::engine::BotDayCost;
use super::model::BotStatus;
use super::today::{BotNeedsYou, BotTodayFeed};
use super::wire::capitalized;
use crate::logic::clock::LocalClock;
use crate::logic::swift;

#[derive(Debug, Clone, uniffi::Record)]
pub struct BotDayInput {
    pub bot_name: String,
    pub status: BotStatus,
    /// None while it loads, or for a bot without a feed.
    pub feed: Option<BotTodayFeed>,
    /// What waits, without what the user just answered (`BotFeeds.needs_you`).
    pub needs_you: Vec<BotNeedsYou>,
    /// Cards that wait in the home thread and that the feed does not have.
    pub waiting_elsewhere: u32,
    pub cost: Option<BotDayCost>,
    /// The bot pays for its requests (a native engine).
    pub shows_spend: bool,
    /// Turns in the queue.
    pub queued: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotEventKind {
    Done,
    Proactive,
    Briefing,
    Waiting,
    /// To come: a check, a briefing, a scheduled task.
    NextCheck,
    NextBriefing,
    Schedule,
}

/// Something done, or to come.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotDayEvent {
    pub id: String,
    pub kind: BotEventKind,
    pub at: i64,
    pub title: String,
    pub detail: Option<String>,
    pub past: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotHighlightKind {
    Waiting,
    Done,
    Quiet,
    Proactive,
    Busiest,
    Budget,
    Calm,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotHighlight {
    pub kind: BotHighlightKind,
    pub sentence: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotFactKind {
    /// In amber.
    NeedsYou,
    /// Works now: the mark moves.
    Working,
    Usual,
    Planned,
    NextRun,
    Spend,
    Queue,
}

/// A fact beside the ring.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotFact {
    pub kind: BotFactKind,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub value: String,
    pub label: String,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct BotChartPoint {
    pub at_ms: i64,
    pub value: f64,
}

/// "Work done" when there is enough to draw.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BotWorkChart {
    pub points: Vec<BotChartPoint>,
    /// One bar per day, else per hour.
    pub by_day: bool,
    /// "Last 7 days" or "Today".
    pub span: String,
}

/// Parts of the ring, their sum is 1, or 0 on an empty day.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct BotRing {
    pub done: f64,
    pub running: f64,
    pub waiting: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BotDay {
    pub done_count: u32,
    pub proactive_count: u32,
    pub waiting_count: u32,
    pub approvals_waiting: u32,
    pub running: bool,
    pub quiet_checks: i64,
    /// Things done per hour of the day, 0 to 23.
    pub hourly: Vec<u32>,
    /// In the order of time: what was done, then the next three to come.
    pub events: Vec<BotDayEvent>,
    pub next_run_at: Option<i64>,
    pub next_run_title: Option<String>,
    /// Runs planned before midnight.
    pub planned_today: u32,
    /// Mean of the six days before, once three of them had work.
    pub usual: Option<f64>,
    /// A full ring means it is reached.
    pub goal: f64,
    pub goal_share: f64,
    pub ring: BotRing,
    /// Where the mark of the usual day stands on the ring, 0 to 1.
    pub usual_mark: Option<f64>,
    /// Spent against the limit; above 1 when it is over.
    pub budget_share: Option<f64>,
    /// "Busier than usual".
    pub sentence: String,
    /// Three at most, the most urgent first.
    pub highlights: Vec<BotHighlight>,
    /// Four at most.
    pub facts: Vec<BotFact>,
    /// Instead of what waits: "Nothing waiting".
    pub calm: Option<String>,
    pub chart: Option<BotWorkChart>,
    /// The last 12 hours, for the small bars beside the sentence without a chart.
    pub last_hours: Vec<u32>,
    /// From the first active hour to now, 8 bars at least once the day has them.
    pub active_hours: Vec<u32>,
    /// What a screen reader says of the ring.
    pub ring_label: String,
}

/// "12 min", "1 hr 5 min", "3 hr".
#[uniffi::export]
pub fn bot_duration_text(minutes: i64) -> String {
    match (minutes / 60, minutes % 60) {
        (0, m) => format!("{m} min"),
        (h, 0) => format!("{h} hr"),
        (h, m) => format!("{h} hr {m} min"),
    }
}

/// "in 12 min", "at 18:00", "now".
#[uniffi::export]
pub fn bot_when_text(at_ms: i64, clock: LocalClock) -> String {
    match clock.minutes_until(at_ms) {
        ..=0 => "now".into(),
        m @ 1..60 => format!("in {m} min"),
        _ => format!("at {}", clock.time(at_ms)),
    }
}

/// "1.23 $", or a dash without a reading.
#[uniffi::export]
pub fn bot_usd_text(usd: Option<f64>) -> String {
    usd.map_or("\u{2013}".into(), |v| format!("{v:.2} $"))
}

/// The title of something done, never the raw slash command.
pub(super) fn done_title(raw: &str) -> String {
    let line = swift::trim_spaces(swift::lines(raw).next().unwrap_or(""));
    let Some(command) = line.strip_prefix('/') else {
        return if line.is_empty() { "Turn" } else { line }.into();
    };
    // `split(separator: " ", maxSplits: 1)`: spaces at the start give no part.
    let command = command.trim_start_matches(' ');
    let (name, rest) = command.split_once(' ').unwrap_or((command, ""));
    let rest = swift::trim_spaces(rest);
    if !rest.is_empty() {
        capitalized(rest)
    } else if name.is_empty() {
        "Turn".into()
    } else {
        capitalized(&name.replace(['_', '-'], " "))
    }
}

/// Where something done came from, when it says something.
pub(super) fn source_text(source: Option<&str>, kind: &str) -> Option<String> {
    let text = match (kind, source.unwrap_or("").to_lowercase().as_str()) {
        ("proactive", _) => "On its own",
        ("briefing", _) => return None,
        (_, "app" | "user" | "chat") => "You",
        (_, "schedule" | "scheduled" | "cron") => "Scheduled",
        (_, "heartbeat") => "On its own",
        (_, "bot") => "Another bot",
        (_, "webhook") => "Webhook",
        (_, "telegram") => "Telegram",
        (_, "imessage") => "iMessage",
        (_, "slack") => "Slack",
        (_, "discord") => "Discord",
        (_, "email" | "mail") => "Mail",
        _ => return None,
    };
    Some(text.into())
}

/// The mean of the days, once three had work.
pub(super) fn usual(days: &[i64]) -> Option<f64> {
    let active = days.iter().filter(|d| **d > 0).count();
    (active >= 3).then(|| days.iter().sum::<i64>() as f64 / days.len() as f64)
}

pub(super) fn usual_text(v: f64) -> String {
    format!("{}", v.round() as i64)
}

/// The day against the usual one.
pub(super) fn pace_sentence(done: u32, to_do: u32, usual: Option<f64>) -> String {
    let d = f64::from(done);
    match usual.filter(|u| *u > 0.0) {
        Some(_) if done == 0 && to_do == 0 => "Quiet day so far".into(),
        Some(u) if d > u * 1.25 => "Busier than usual".into(),
        Some(u) if d >= u => "A usual day's work, done".into(),
        Some(u) if d < u * 0.5 => "Quieter than usual so far".into(),
        Some(_) => "On its usual pace".into(),
        None if to_do == 1 => "1 thing still to do".into(),
        None if to_do > 0 => format!("{to_do} things still to do"),
        None if done > 0 => "Everything asked today is done".into(),
        None => "Quiet day so far".into(),
    }
}

struct Coming {
    at: i64,
    title: String,
    kind: BotEventKind,
    key: String,
}

fn coming(feed: &BotTodayFeed) -> Vec<Coming> {
    let u = &feed.upcoming;
    let mut out = Vec::new();
    let mut push = |at: Option<i64>, title: &str, kind, key: String| {
        out.extend(at.map(|at| Coming {
            at,
            title: title.into(),
            kind,
            key,
        }));
    };
    let check = u.next_check_at.filter(|_| feed.proactive.enabled);
    push(check, "Next check", BotEventKind::NextCheck, "check".into());
    for (at, title, key) in [
        (u.morning_briefing_at, "Morning briefing", "morning"),
        (u.evening_briefing_at, "Evening briefing", "evening"),
    ] {
        push(at, title, BotEventKind::NextBriefing, key.into());
    }
    for s in &u.schedules {
        let title = if s.title.is_empty() {
            "Scheduled task"
        } else {
            &s.title
        };
        push(
            s.next_run_at,
            title,
            BotEventKind::Schedule,
            format!("sched:{}", s.id),
        );
    }
    out.sort_by_key(|c| c.at);
    out
}

fn past_events(input: &BotDayInput) -> Vec<BotDayEvent> {
    const WAITING: &str = "Waiting for your OK";
    let done = input
        .feed
        .iter()
        .flat_map(|f| &f.done)
        .map(|d| BotDayEvent {
            id: format!("done:{}", d.id),
            kind: match d.kind.as_str() {
                "briefing" => BotEventKind::Briefing,
                "proactive" => BotEventKind::Proactive,
                _ => BotEventKind::Done,
            },
            at: d.at,
            title: if d.kind == "turn" {
                done_title(&d.title)
            } else if d.title.is_empty() {
                "Turn".into()
            } else {
                d.title.clone()
            },
            detail: source_text(d.source.as_deref(), &d.kind),
            past: true,
        });
    let waiting = input.needs_you.iter().filter_map(|n| match n {
        BotNeedsYou::Approval {
            request_id,
            title,
            opened_at,
            ..
        } if *opened_at > 0 => Some(BotDayEvent {
            id: format!("wait:{request_id}"),
            kind: BotEventKind::Waiting,
            at: *opened_at,
            title: if title.is_empty() { WAITING } else { title }.into(),
            detail: Some(WAITING.into()),
            past: true,
        }),
        _ => None,
    });
    done.chain(waiting).collect()
}

/// The first hour of a window that ends now: the first active one, `back` hours ago at least.
fn window_start(hourly: &[u32], hour: usize, back: usize) -> usize {
    let first = hourly.iter().position(|n| *n > 0).unwrap_or(hour);
    first.min(hour.saturating_sub(back))
}

fn work_chart(
    history: &[i64],
    hourly: &[u32],
    done: u32,
    clock: LocalClock,
) -> Option<BotWorkChart> {
    let today = clock.today();
    if history.len() >= 6 && history.iter().filter(|n| **n > 0).count() >= 3 {
        let past = &history[history.len() - 6..];
        let day = |(i, n): (i64, &i64)| BotChartPoint {
            at_ms: clock.start_ms(today - 6 + i),
            value: *n as f64,
        };
        let now = BotChartPoint {
            at_ms: clock.start_ms(today),
            value: f64::from(done),
        };
        return Some(BotWorkChart {
            points: (0i64..).zip(past).map(day).chain([now]).collect(),
            by_day: true,
            span: "Last 7 days".into(),
        });
    }
    if hourly.iter().filter(|n| **n > 0).count() < 3 {
        return None;
    }
    let hour = clock.hour(clock.now_ms);
    let point = |h: usize| BotChartPoint {
        at_ms: clock.start_ms(today) + h as i64 * 3_600_000,
        value: f64::from(hourly[h]),
    };
    let from = window_start(hourly, hour, 5);
    Some(BotWorkChart {
        points: (from..=hour).map(point).collect(),
        by_day: false,
        span: "Today".into(),
    })
}

/// Everything the Today tab and the card of a bot draw.
#[uniffi::export]
pub fn bot_day(input: BotDayInput, clock: LocalClock) -> BotDay {
    let feed = input.feed.as_ref();
    let done = feed.map_or(&[][..], |f| &f.done);
    let done_count = done.len() as u32;
    let proactive_count = done.iter().filter(|d| d.is_proactive()).count() as u32;
    let waiting_count = (input.needs_you.len() as u32).max(input.waiting_elsewhere);
    let running = input.status == BotStatus::Working;
    let quiet_checks = feed.map_or(0, |f| f.quiet_checks);
    let history = feed.map_or(&[][..], |f| &f.history);

    let mut hourly = vec![0u32; 24];
    for d in done.iter().filter(|d| d.at > 0) {
        hourly[clock.hour(d.at)] += 1;
    }
    let mut events = past_events(&input);
    let opened: Vec<i64> = input
        .needs_you
        .iter()
        .filter_map(|n| match n {
            BotNeedsYou::Approval { opened_at, .. } => Some(*opened_at),
            _ => None,
        })
        .collect();

    let upcoming = feed.map(coming).unwrap_or_default();
    let midnight = clock.start_ms(clock.today() + 1);
    // The check repeats all day: it is no planned work.
    let planned =
        |c: &&Coming| c.kind != BotEventKind::NextCheck && (clock.now_ms..midnight).contains(&c.at);
    let planned_today = upcoming.iter().filter(planned).count() as u32;
    let next_run_at = upcoming.first().map(|c| c.at);
    let next_run_title = upcoming.first().map(|c| c.title.clone());
    events.extend(upcoming.iter().take(3).map(|c| BotDayEvent {
        id: format!("next:{}", c.key),
        kind: c.kind,
        at: c.at,
        title: c.title.clone(),
        detail: None,
        past: false,
    }));
    events.sort_by(|a, b| (a.at, &a.id).cmp(&(b.at, &b.id)));

    let usual = usual(&history[history.len().saturating_sub(6)..]);
    let to_do = waiting_count + u32::from(running) + planned_today;
    let goal = usual
        .unwrap_or(0.0)
        .max(f64::from(done_count + to_do))
        .max(1.0);
    let goal_share = (f64::from(done_count) / goal).min(1.0);
    let parts = f64::from(done_count + u32::from(running) + waiting_count);
    let share = |n: u32| {
        if parts > 0.0 {
            f64::from(n) / parts
        } else {
            0.0
        }
    };

    let spend = input.cost.as_ref().and_then(|c| c.usd);
    let limit = input.cost.as_ref().map(|c| c.limit_usd);
    let budget_share = spend.zip(limit.filter(|l| *l > 0.0)).map(|(s, l)| s / l);

    let highlights = highlights(
        &input.bot_name,
        opened.iter().copied().filter(|at| *at > 0).min(),
        (done_count, proactive_count, quiet_checks),
        &hourly,
        budget_share,
        clock,
    );
    let mut facts = Vec::new();
    let mut fact = |kind, symbol: &str, value: String, label: String| {
        facts.push(BotFact {
            kind,
            symbol: symbol.into(),
            value,
            label,
        });
    };
    if waiting_count > 0 {
        let label = if waiting_count == 1 {
            "needs you"
        } else {
            "need you"
        };
        let value = waiting_count.to_string();
        fact(
            BotFactKind::NeedsYou,
            "hand.raised.fill",
            value,
            label.into(),
        );
    }
    if running {
        fact(
            BotFactKind::Working,
            "bolt.fill",
            "Working".into(),
            "now".into(),
        );
    }
    if let Some(u) = usual {
        let label = "on a usual day".into();
        fact(BotFactKind::Usual, "chart.bar.fill", usual_text(u), label);
    } else if planned_today > 0 {
        let label = "more planned today".into();
        fact(
            BotFactKind::Planned,
            "calendar",
            planned_today.to_string(),
            label,
        );
    }
    if let Some(at) = next_run_at {
        let label = next_run_title
            .as_deref()
            .unwrap_or("next run")
            .to_lowercase();
        let value = capitalized(&bot_when_text(at, clock));
        fact(BotFactKind::NextRun, "clock.fill", value, label);
    }
    if let Some(usd) = spend.filter(|s| input.shows_spend && *s > 0.0) {
        let label = limit.map_or("today".into(), |l| format!("of {l:.2} $ today"));
        fact(
            BotFactKind::Spend,
            "dollarsign.circle.fill",
            bot_usd_text(Some(usd)),
            label,
        );
    }
    if !input.shows_spend && input.queued > 0 {
        let label = "in the queue".into();
        fact(
            BotFactKind::Queue,
            "tray.full.fill",
            input.queued.to_string(),
            label,
        );
    }
    facts.truncate(4);

    let mut ring_label = format!("{done_count} done today");
    if let Some(u) = usual {
        ring_label += &format!(", usual day {}", usual_text(u));
    }
    if goal_share >= 1.0 && done_count > 0 {
        ring_label += ", goal reached";
    }
    if let (true, Some(s), Some(l)) = (input.shows_spend, spend, limit) {
        ring_label += &format!(", spent {s:.2} dollars of {l:.2}");
    }

    let hour = clock.hour(clock.now_ms);
    let recent = &hourly[(hour + 1).saturating_sub(12)..=hour];
    let padding = std::iter::repeat_n(0, 12 - recent.len());
    let calm = waiting_count == 0 && !running && input.queued == 0;
    BotDay {
        chart: work_chart(history, &hourly, done_count, clock),
        last_hours: padding.chain(recent.iter().copied()).collect(),
        active_hours: hourly[window_start(&hourly, hour, 7)..=hour].to_vec(),
        ring: BotRing {
            done: share(done_count),
            running: share(u32::from(running)),
            waiting: share(waiting_count),
        },
        usual_mark: usual.filter(|u| *u > 0.0 && *u < goal).map(|u| u / goal),
        sentence: pace_sentence(done_count, to_do, usual),
        calm: calm.then(|| {
            if facts.is_empty() {
                "Nothing waiting, nothing planned"
            } else {
                "Nothing waiting"
            }
            .into()
        }),
        approvals_waiting: opened.len() as u32,
        done_count,
        proactive_count,
        waiting_count,
        running,
        quiet_checks,
        hourly,
        events,
        next_run_at,
        next_run_title,
        planned_today,
        usual,
        goal,
        goal_share,
        budget_share,
        highlights,
        facts,
        ring_label,
    }
}

fn highlights(
    bot_name: &str,
    oldest_wait: Option<i64>,
    (done, proactive, quiet_checks): (u32, u32, i64),
    hourly: &[u32],
    budget_share: Option<f64>,
    clock: LocalClock,
) -> Vec<BotHighlight> {
    use BotHighlightKind::*;
    let mut out = Vec::new();
    let mut say = |kind, sentence: String| out.push(BotHighlight { kind, sentence });
    if let Some(at) = oldest_wait {
        let minutes = ((clock.now_ms - at) / 60_000).max(1);
        say(
            Waiting,
            format!("Waiting for your OK for {}", bot_duration_text(minutes)),
        );
    }
    match (done, quiet_checks) {
        (1, _) => say(Done, "Did 1 thing today".into()),
        (2.., _) => say(Done, format!("Did {done} things today")),
        (0, 1) => say(Quiet, "Checked in once, nothing to report".into()),
        (0, 2..) => say(
            Quiet,
            format!("Checked in {quiet_checks} times, nothing to report"),
        ),
        _ => {}
    }
    let most = hourly.iter().copied().max().unwrap_or(0);
    let busiest = hourly.iter().position(|n| *n == most && most > 0);
    let spread = hourly.iter().filter(|n| **n > 0).count() >= 2;
    match (proactive, busiest) {
        (1, _) => say(Proactive, "Spoke first once".into()),
        (2.., _) => say(Proactive, format!("Spoke first {proactive} times")),
        // With one active hour it says nothing new.
        (0, Some(h)) if done >= 3 && spread => {
            say(Busiest, format!("Busiest around {}", clock.hour_text(h)));
        }
        _ => {}
    }
    match budget_share {
        Some(1.0..) => say(Budget, "Reached today's spend cap".into()),
        Some(s @ 0.8..) => {
            let percent = (s * 100.0).round() as i64;
            say(Budget, format!("Used {percent}% of today's spend cap"));
        }
        _ => {}
    }
    if out.is_empty() {
        out.push(BotHighlight {
            kind: Calm,
            sentence: format!("{bot_name} has a quiet day so far"),
        });
    }
    out.truncate(3);
    out
}
