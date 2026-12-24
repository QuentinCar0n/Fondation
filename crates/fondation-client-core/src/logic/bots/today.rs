//! The Today feed of a proactive bot, its settings, and their texts (`BotProactiveModels.swift`).
//! What a finished turn notifies is in [`crate::logic::notices::proactive`]; the fold of the quiet
//! checks in the conversation is in [`crate::logic::timeline`].

use crate::logic::machine_words::words;
use serde_json::json;

use super::model::BotTemplate;
use super::wire::{Obj, object};
use crate::logic::clock::LocalClock;
use crate::logic::error::LogicError;

/// What a proactive bot reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotProactiveSource {
    MailCalendar,
    Channels,
    FondationThreads,
    Web,
}

const SOURCES: [(BotProactiveSource, &str, &str, &str, &str); 4] = [
    (
        BotProactiveSource::MailCalendar,
        "mail_calendar",
        "Mail & Calendar",
        "Reads Apple Mail, Calendar and Reminders on this Mac: mail to answer, events, conflicts.",
        "envelope.badge",
    ),
    (
        BotProactiveSource::Channels,
        "channels",
        "Unanswered messages",
        "iMessage and Telegram messages nobody answered.",
        "bubble.left.and.bubble.right",
    ),
    (
        BotProactiveSource::FondationThreads,
        "fondation_threads",
        "Fondation threads",
        "Threads stuck, waiting for approval, or finished.",
        "rectangle.stack",
    ),
    (
        BotProactiveSource::Web,
        "web",
        "Web",
        "News on the topics you care about.",
        "globe",
    ),
];

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotProactiveSourceInfo {
    pub source: BotProactiveSource,
    pub label: String,
    pub detail: String,
    pub symbol: String,
}

/// The sources, in order.
#[uniffi::export]
pub fn bot_proactive_sources() -> Vec<BotProactiveSourceInfo> {
    let info =
        |(source, _, label, detail, symbol): &(BotProactiveSource, &str, &str, &str, &str)| {
            BotProactiveSourceInfo {
                source: *source,
                label: (*label).into(),
                detail: (*detail).into(),
                symbol: (*symbol).into(),
            }
        };
    SOURCES.iter().map(info).collect()
}

/// Where a proactive message goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotDelivery {
    App,
    Imessage,
    Telegram,
}

impl BotDelivery {
    fn from_wire(s: &str) -> Option<Self> {
        Some(match s {
            "app" => Self::App,
            "imessage" => Self::Imessage,
            "telegram" => Self::Telegram,
            _ => return None,
        })
    }

    fn wire(self) -> &'static str {
        match self {
            Self::App => "app",
            Self::Imessage => "imessage",
            Self::Telegram => "telegram",
        }
    }
}

#[uniffi::export]
pub fn bot_delivery_label(delivery: BotDelivery) -> String {
    match delivery {
        BotDelivery::App => "Fondation app",
        BotDelivery::Imessage => "iMessage",
        BotDelivery::Telegram => "Telegram",
    }
    .into()
}

/// Times are `HH:mm`, in the zone of the machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotQuietHours {
    pub enabled: bool,
    pub start: String,
    pub end: String,
}

impl BotQuietHours {
    fn read(o: Obj) -> Self {
        Self {
            enabled: o.bool("enabled").unwrap_or(true),
            start: o.str("start").unwrap_or_else(|| "22:00".into()),
            end: o.str("end").unwrap_or_else(|| "08:00".into()),
        }
    }

    /// "22:00 – 08:00".
    fn label(&self) -> String {
        format!("{} \u{2013} {}", self.start, self.end)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotBriefing {
    pub enabled: bool,
    pub time: String,
}

impl BotBriefing {
    fn read(o: Option<Obj>, default: &str) -> Self {
        let read = |o: Obj| {
            Some(Self {
                enabled: o.bool("enabled")?,
                time: o.str("time")?,
            })
        };
        o.and_then(read).unwrap_or_else(|| Self {
            enabled: false,
            time: default.into(),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotProactiveSettings {
    pub enabled: bool,
    /// 5 to 1440.
    pub heartbeat_minutes: i64,
    pub quiet_hours: BotQuietHours,
    pub sources: Vec<BotProactiveSource>,
    pub instructions: String,
    pub delivery: BotDelivery,
    pub morning: BotBriefing,
    pub evening: BotBriefing,
}

fn settings(o: Obj) -> BotProactiveSettings {
    let briefings = o.obj("briefings");
    let sources = o.strings("sources").unwrap_or_default();
    let known = |s: &String| SOURCES.iter().find(|x| x.1 == s).map(|x| x.0);
    BotProactiveSettings {
        enabled: o.bool("enabled").unwrap_or(false),
        heartbeat_minutes: o.int("heartbeatMinutes").unwrap_or(30),
        quiet_hours: o.obj("quietHours").map_or_else(
            || BotQuietHours {
                enabled: true,
                start: "22:00".into(),
                end: "08:00".into(),
            },
            BotQuietHours::read,
        ),
        sources: sources.iter().filter_map(known).collect(),
        instructions: o.text("instructions"),
        delivery: o
            .str("delivery")
            .and_then(|d| BotDelivery::from_wire(&d))
            .unwrap_or(BotDelivery::App),
        morning: BotBriefing::read(briefings.and_then(|b| b.obj("morning")), "08:00"),
        evening: BotBriefing::read(briefings.and_then(|b| b.obj("evening")), "18:00"),
    }
}

/// `GET /api/bots/<id>/proactive`. `{}` gives the defaults.
#[uniffi::export]
pub fn bot_proactive_settings(json: String) -> Result<BotProactiveSettings, LogicError> {
    object(&json, |o| Some(settings(o))).ok_or_else(|| LogicError::Json {
        detail: "not the settings of a bot".into(),
    })
}

/// The body of `PUT /api/bots/<id>/proactive`.
#[uniffi::export]
pub fn bot_proactive_settings_json(settings: BotProactiveSettings) -> String {
    let s = settings;
    let sources: Vec<&str> = s.sources.iter().map(|x| SOURCES[*x as usize].1).collect();
    let briefing = |b: &BotBriefing| json!({ "enabled": b.enabled, "time": b.time });
    json!({
        "enabled": s.enabled,
        "heartbeatMinutes": s.heartbeat_minutes,
        "quietHours": { "enabled": s.quiet_hours.enabled, "start": s.quiet_hours.start,
            "end": s.quiet_hours.end },
        "sources": sources,
        "instructions": s.instructions,
        "delivery": s.delivery.wire(),
        "briefings": { "morning": briefing(&s.morning), "evening": briefing(&s.evening) },
    })
    .to_string()
}

/// The settings a template starts with; none when it is not proactive.
#[uniffi::export]
pub fn bot_template_proactive(template: BotTemplate) -> Option<BotProactiveSettings> {
    let defaults = || object("{}", |o| Some(settings(o)));
    let mut s = defaults()?;
    s.enabled = true;
    match template {
        BotTemplate::Assistant => {
            s.sources = vec![
                BotProactiveSource::MailCalendar,
                BotProactiveSource::Channels,
            ];
            s.morning.enabled = true;
        }
        BotTemplate::OpsNight => {
            s.heartbeat_minutes = 15;
            // It works while the user sleeps.
            s.quiet_hours.enabled = false;
            s.sources = vec![BotProactiveSource::FondationThreads];
        }
        _ => return None,
    }
    Some(s)
}

/// "every 30 min", "every hour", "every 2 hours".
#[uniffi::export]
pub fn bot_interval_text(minutes: i64) -> String {
    match minutes {
        60 => "every hour".into(),
        m if m % 60 == 0 => format!("every {} hours", m / 60),
        m => format!("every {m} min"),
    }
}

/// "Checks in every 30 min · Mail & Calendar · morning briefing at 08:00 · quiet 22:00 – 08:00".
#[uniffi::export]
pub fn bot_proactive_summary(settings: BotProactiveSettings) -> String {
    let s = settings;
    let mut parts = vec![format!(
        "Checks in {}",
        bot_interval_text(s.heartbeat_minutes)
    )];
    let label = |x: &BotProactiveSource| SOURCES[*x as usize].2;
    if !s.sources.is_empty() {
        let labels: Vec<&str> = s.sources.iter().map(label).collect();
        parts.push(labels.join(", "));
    }
    for (name, b) in [("morning", &s.morning), ("evening", &s.evening)] {
        if b.enabled {
            parts.push(format!("{name} briefing at {}", b.time));
        }
    }
    if s.quiet_hours.enabled {
        parts.push(format!("quiet {}", s.quiet_hours.label()));
    }
    parts.join(" · ")
}

// ---- What the bot may read on the Mac ----

/// One line of the access of a proactive bot to Mail, Calendars and Reminders.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotLocalDataLine {
    pub label: String,
    pub ok: bool,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotLocalData {
    pub lines: Vec<BotLocalDataLine>,
    pub all_granted: bool,
    /// The Mac can still ask: "Allow" shows (`BotCall::RequestLocalData`).
    pub can_ask: bool,
    /// Only System Settings can change it now.
    pub needs_system_settings: bool,
}

/// `GET /api/bots/local-data/status`.
#[uniffi::export]
pub fn bot_local_data(json: String) -> Option<BotLocalData> {
    object(&json, |o| {
        let value = |key: &str| o.str(key).unwrap_or_else(|| "unknown".into());
        let (mail, calendar, reminders) = (value("mail"), value("calendar"), value("reminders"));
        let line = |label: &str, ok, detail: &str| BotLocalDataLine {
            label: label.into(),
            ok,
            detail: words(detail),
        };
        let access = |label, v: &str| {
            let detail = match v {
                "ok" => "Allowed",
                "not_determined" => "Not allowed yet",
                "write_only" => "Add-only access: allow full access in System Settings",
                _ => "Refused: allow it in System Settings › Privacy & Security",
            };
            line(label, v == "ok", detail)
        };
        let refused = |v: &str| matches!(v, "denied" | "write_only" | "restricted");
        let lines = if o.str("helper").as_deref() == Some("ok") {
            let detail = match mail.as_str() {
                "ok" => "Allowed (every account set up in Mail)",
                "no_mail" => "Apple Mail is not set up on this Mac",
                "full_disk_access" => "Needs Full Disk Access for Fondation Computer Helper",
                _ => "Unknown",
            };
            vec![
                line("Mail", mail == "ok", detail),
                access("Calendars", &calendar),
                access("Reminders", &reminders),
            ]
        } else {
            vec![line(
                "Mail & Calendar",
                false,
                "The computer helper is not running. Open the Bots page on the Mac to start it.",
            )]
        };
        Some(BotLocalData {
            lines,
            all_granted: [&mail, &calendar, &reminders].iter().all(|v| *v == "ok"),
            can_ask: calendar == "not_determined" || reminders == "not_determined",
            needs_system_settings: mail == "full_disk_access"
                || refused(&calendar)
                || refused(&reminders),
        })
    })
}

// ---- The feed ----

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotLoopStatus {
    Open,
    Done,
    Snoozed,
}

/// Something the bot follows up.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotLoop {
    pub id: String,
    pub title: String,
    pub due_at: Option<i64>,
    pub status: BotLoopStatus,
    pub snoozed_until: Option<i64>,
    pub source_ref: Option<String>,
    pub created_at: i64,
    pub done_at: Option<i64>,
}

impl BotLoop {
    fn read(o: Obj) -> Option<Self> {
        Some(Self {
            id: o.str("id")?,
            title: o.text("title"),
            due_at: o.int("dueAt"),
            status: match o.text("status").as_str() {
                "done" => BotLoopStatus::Done,
                "snoozed" => BotLoopStatus::Snoozed,
                _ => BotLoopStatus::Open,
            },
            snoozed_until: o.int("snoozedUntil"),
            source_ref: o.str("sourceRef"),
            created_at: o.int("createdAt").unwrap_or(0),
            done_at: o.int("doneAt"),
        })
    }

    /// When it asks for attention.
    fn attention_at(&self) -> Option<i64> {
        if self.status == BotLoopStatus::Snoozed {
            self.snoozed_until
        } else {
            self.due_at
        }
    }
}

/// `POST /api/bots/<id>/loops`.
#[uniffi::export]
pub fn bot_loop(json: String) -> Option<BotLoop> {
    object(&json, BotLoop::read)
}

/// Something that waits for the user.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotNeedsYou {
    Approval {
        request_id: String,
        thread_id: String,
        title: String,
        detail: String,
        opened_at: i64,
    },
    /// A line the bot would like to keep in its memory.
    Suggestion {
        id: String,
        text: String,
        reason: String,
        created_at: i64,
    },
    FollowUp {
        follow_up: BotLoop,
    },
}

impl BotNeedsYou {
    fn read(o: Obj) -> Option<Self> {
        Some(match o.str("kind")?.as_str() {
            "approval" => Self::Approval {
                request_id: o.str("requestId")?,
                thread_id: o.str("threadId")?,
                title: o.str("title")?,
                detail: o.str("detail")?,
                opened_at: o.int("openedAt")?,
            },
            "memory" => Self::Suggestion {
                id: o.str("id")?,
                text: o.text("text"),
                reason: o.text("reason"),
                created_at: o.int("createdAt").unwrap_or(0),
            },
            "loop" => Self::FollowUp {
                follow_up: BotLoop::read(o)?,
            },
            _ => return None,
        })
    }

    pub(super) fn key(&self) -> String {
        match self {
            Self::Approval { request_id, .. } => format!("approval:{request_id}"),
            Self::Suggestion { id, .. } => format!("memory:{id}"),
            Self::FollowUp { follow_up } => format!("loop:{}", follow_up.id),
        }
    }
}

/// Identity of an item, for `BotFeeds.hide`.
#[uniffi::export]
pub fn bot_needs_you_key(item: BotNeedsYou) -> String {
    item.key()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotDoneItem {
    pub id: String,
    /// `proactive`, `briefing` or `turn`.
    pub kind: String,
    pub at: i64,
    pub title: String,
    pub text: Option<String>,
    pub inbox_id: String,
    pub delivered_via: Option<BotDelivery>,
    pub source: Option<String>,
}

impl BotDoneItem {
    fn read(o: Obj) -> Option<Self> {
        Some(Self {
            id: o.str("id")?,
            kind: o.str("kind").unwrap_or_else(|| "turn".into()),
            at: o.int("at").unwrap_or(0),
            title: o.text("title"),
            text: o.str("text"),
            inbox_id: o.text("inboxId"),
            delivered_via: o
                .str("deliveredVia")
                .and_then(|d| BotDelivery::from_wire(&d)),
            source: o.str("source"),
        })
    }

    /// What the bot said on its own.
    pub(super) fn is_proactive(&self) -> bool {
        matches!(self.kind.as_str(), "proactive" | "briefing")
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct BotCheckState {
    pub enabled: bool,
    pub heartbeat_minutes: i64,
    /// The quiet hours run now.
    pub quiet_now: bool,
    pub next_check_at: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotUpcomingRun {
    pub id: String,
    pub title: String,
    pub next_run_at: Option<i64>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct BotUpcoming {
    pub next_check_at: Option<i64>,
    pub morning_briefing_at: Option<i64>,
    pub evening_briefing_at: Option<i64>,
    pub quiet_hours: Option<BotQuietHours>,
    pub schedules: Vec<BotUpcomingRun>,
    pub loops: Vec<BotLoop>,
}

/// The day of a bot.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct BotTodayFeed {
    pub bot_id: String,
    pub generated_at: i64,
    pub proactive: BotCheckState,
    pub needs_you: Vec<BotNeedsYou>,
    pub done: Vec<BotDoneItem>,
    /// Checks that had nothing to say.
    pub quiet_checks: i64,
    pub quiet_since: Option<i64>,
    pub upcoming: BotUpcoming,
    /// Things done on each of the 7 days before today, oldest first.
    pub history: Vec<i64>,
}

/// `GET /api/bots/<id>/today`.
#[uniffi::export]
pub fn bot_today_feed(json: String) -> Option<BotTodayFeed> {
    object(&json, |o| {
        let checks = o.obj("quietChecks").and_then(|q| {
            // The count is required: without it the whole object is left out.
            Some((q.int("count")?, q.int("since")))
        });
        let (quiet_checks, quiet_since) = checks.unwrap_or((0, None));
        let proactive = o.obj("proactive").and_then(|p| {
            Some(BotCheckState {
                enabled: p.bool("enabled")?,
                heartbeat_minutes: p.int("heartbeatMinutes")?,
                quiet_now: p.bool("quietNow")?,
                next_check_at: p.int("nextCheckAt"),
            })
        });
        let upcoming = o.obj("upcoming").map(|u| BotUpcoming {
            next_check_at: u.int("nextCheckAt"),
            morning_briefing_at: u.int("morningBriefingAt"),
            evening_briefing_at: u.int("eveningBriefingAt"),
            quiet_hours: u.obj("quietHours").map(BotQuietHours::read),
            schedules: u.list("schedules", |s| {
                Some(BotUpcomingRun {
                    id: s.str("id")?,
                    title: s.str("title")?,
                    next_run_at: s.int("nextRunAt"),
                })
            }),
            loops: u.list("loops", BotLoop::read),
        });
        let history = o.get("history").and_then(|h| {
            let list = h.as_array()?;
            list.iter().map(crate::logic::swift::as_int).collect()
        });
        Some(BotTodayFeed {
            bot_id: o.text("botId"),
            generated_at: o.int("generatedAt").unwrap_or(0),
            proactive: proactive.unwrap_or(BotCheckState {
                heartbeat_minutes: 30,
                ..Default::default()
            }),
            needs_you: o.list("needsYou", BotNeedsYou::read),
            done: o.list("done", BotDoneItem::read),
            quiet_checks,
            quiet_since,
            upcoming: upcoming.unwrap_or_default(),
            history: history.unwrap_or_default(),
        })
    })
}

/// "Proactive · next check in 12 min".
#[uniffi::export]
pub fn bot_proactive_pill(state: BotCheckState, clock: LocalClock) -> String {
    let next = match state.next_check_at {
        None => "off".into(),
        Some(at) if state.quiet_now => format!("quiet until {}", clock.time(at)),
        Some(at) => match clock.minutes_until(at) {
            ..=0 => "checking now".into(),
            m @ 1..60 => format!("next check in {m} min"),
            _ => format!("next check at {}", clock.time(at)),
        },
    };
    format!("Proactive · {next}")
}

#[uniffi::export]
pub fn bot_quiet_checks_text(count: i64) -> String {
    if count == 1 {
        "1 quiet check".into()
    } else {
        format!("{count} quiet checks")
    }
}

/// The tile "Follow-ups": "2 tomorrow", "1 later", "None".
#[uniffi::export]
pub fn bot_follow_ups_text(loops: Vec<BotLoop>, clock: LocalClock) -> String {
    let open: Vec<&BotLoop> = loops
        .iter()
        .filter(|l| l.status != BotLoopStatus::Done)
        .collect();
    let is_tomorrow =
        |l: &&&BotLoop| l.attention_at().map(|at| clock.day(at)) == Some(clock.today() + 1);
    match (open.len(), open.iter().filter(is_tomorrow).count()) {
        (0, _) => "None".into(),
        (n, 0) => format!("{n} later"),
        (_, n) => format!("{n} tomorrow"),
    }
}

/// "Due today 15:00", "Overdue since Dec 18", "Snoozed until tomorrow 09:00", "From mail".
#[uniffi::export]
pub fn bot_loop_detail(follow_up: BotLoop, clock: LocalClock) -> String {
    let l = follow_up;
    let Some(at) = l.attention_at() else {
        return match l.source_ref {
            Some(from) => format!("From {from}"),
            None => "No due date".into(),
        };
    };
    let prefix = if l.status == BotLoopStatus::Snoozed {
        "Snoozed until"
    } else if at < clock.now_ms {
        "Overdue since"
    } else {
        "Due"
    };
    match clock.day(at) - clock.today() {
        0 if prefix == "Due" => format!("Due today {}", clock.time(at)),
        0 => format!("{prefix} {}", clock.time(at)),
        1 => format!("{prefix} tomorrow {}", clock.time(at)),
        _ => format!("{prefix} {}", clock.month_day(at)),
    }
}

/// The tile of a card or of a row of the day.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotTile {
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// RGB; none: the amber of "Needs you" of the theme.
    pub color: Option<u32>,
}

/// The pink of what a bot does on its own, the same in every theme.
const PINK: u32 = 0xDB2777;
const BLUE: u32 = 0x3B82F6;

fn tile(symbol: &str, color: impl Into<Option<u32>>) -> BotTile {
    BotTile {
        symbol: symbol.into(),
        color: color.into(),
    }
}

#[uniffi::export]
pub fn bot_needs_you_tile(item: BotNeedsYou) -> BotTile {
    match item {
        BotNeedsYou::Approval { .. } => tile("hand.raised.fill", None),
        BotNeedsYou::Suggestion { .. } => tile("sparkle", PINK),
        BotNeedsYou::FollowUp { .. } => tile("arrow.uturn.backward", BLUE),
    }
}

#[uniffi::export]
pub fn bot_done_tile(item: BotDoneItem) -> BotTile {
    let evening =
        item.source.as_deref() == Some("evening") || item.title.to_lowercase().contains("evening");
    match item.kind.as_str() {
        "briefing" if evening => tile("moon.stars.fill", 0xA855F7),
        "briefing" => tile("sun.horizon.fill", 0x22C55E),
        "proactive" => tile("sparkle", PINK),
        _ => tile("checkmark.bubble.fill", BLUE),
    }
}
