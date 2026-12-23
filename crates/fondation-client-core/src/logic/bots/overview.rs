//! The page of all the bots: their cards and the last things they did (`BotsOverviewViews.swift`).

use super::digest::{BotDay, BotDayEvent, bot_when_text};
use super::journal::bot_journal_time;
use super::words::BotStatusWord;
use crate::logic::clock::LocalClock;

/// How work reaches a bot.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotChannelKind {
    App,
    Schedule,
    Telegram,
    Imessage,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotChannelGlyph {
    pub title: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
}

#[uniffi::export]
pub fn bot_channel_glyph(channel: BotChannelKind) -> BotChannelGlyph {
    let (title, symbol) = match channel {
        BotChannelKind::App => ("Fondation", "bubble.left.fill"),
        BotChannelKind::Schedule => ("Schedule", "calendar"),
        BotChannelKind::Telegram => ("Telegram", "paperplane.fill"),
        BotChannelKind::Imessage => ("iMessage", "message.fill"),
    };
    BotChannelGlyph {
        title: title.into(),
        symbol: symbol.into(),
    }
}

/// The texts of a card.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotCardTexts {
    /// "Live" for a bot that is on and waits for work.
    pub status: String,
    /// "Shipped the notes, 15:05", or "No activity yet".
    pub last_activity: String,
    /// "Next check, in 12 min"; none when nothing is planned: the cell does not show.
    pub next_run: Option<String>,
    /// What a screen reader says.
    pub spoken: String,
}

/// `detail`: what the bot does now, if anything.
#[uniffi::export]
pub fn bot_card_texts(
    name: String,
    word: BotStatusWord,
    day: BotDay,
    channels: Vec<BotChannelKind>,
    detail: Option<String>,
    clock: LocalClock,
) -> BotCardTexts {
    let status = match word {
        BotStatusWord::NeedsYou => "Needs you",
        BotStatusWord::Working => "Working",
        BotStatusWord::Sleeping => "Live",
        BotStatusWord::Paused => "Paused",
    };
    // The first of the newest ones, as `max(by:)` keeps it.
    let newest = |best: Option<&BotDayEvent>, e: &BotDayEvent| best.is_none_or(|b| b.at < e.at);
    let mut last: Option<&BotDayEvent> = None;
    for e in day.events.iter().filter(|e| e.past) {
        if newest(last, e) {
            last = Some(e);
        }
    }
    let last_activity = last.map_or("No activity yet".into(), |e| {
        format!("{}, {}", e.title, bot_journal_time(e.at, clock))
    });
    let next_run = day.next_run_at.map(|at| {
        let title = day.next_run_title.as_deref().filter(|t| !t.is_empty());
        let title = title.unwrap_or("Scheduled task");
        format!("{title}, {}", bot_when_text(at, clock))
    });
    let mut spoken = format!("{name}, {status}");
    if day.done_count > 0 {
        spoken += &format!(", {} done today", day.done_count);
    }
    if let Some(d) = detail {
        spoken += &format!(", {d}");
    }
    if !channels.is_empty() {
        let titles: Vec<String> = channels
            .into_iter()
            .map(|c| bot_channel_glyph(c).title)
            .collect();
        spoken += &format!(". Listens on {}", titles.join(", "));
    }
    spoken += &format!(". Last activity: {last_activity}");
    if let Some(next) = &next_run {
        spoken += &format!(". Next run: {next}");
    }
    BotCardTexts {
        status: status.into(),
        last_activity,
        next_run,
        spoken,
    }
}

/// The events of one bot.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotEvents {
    pub bot_id: String,
    pub bot_name: String,
    pub avatar: String,
    pub events: Vec<BotDayEvent>,
}

/// A line of the list under the cards.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotActivityRow {
    pub id: String,
    pub bot_id: String,
    pub avatar: String,
    pub title: String,
    /// "Ops · 15:05".
    pub subtitle: String,
    pub event: BotDayEvent,
}

/// The five last things done by any bot, the newest first; the list hides when it is empty.
#[uniffi::export]
pub fn bot_recent_activity(bots: Vec<BotEvents>, clock: LocalClock) -> Vec<BotActivityRow> {
    let mut rows: Vec<BotActivityRow> = Vec::new();
    for b in bots {
        rows.extend(
            b.events
                .into_iter()
                .filter(|e| e.past)
                .map(|e| BotActivityRow {
                    id: format!("{}:{}", b.bot_id, e.id),
                    bot_id: b.bot_id.clone(),
                    avatar: b.avatar.clone(),
                    title: e.title.clone(),
                    subtitle: format!("{} · {}", b.bot_name, bot_journal_time(e.at, clock)),
                    event: e,
                }),
        );
    }
    rows.sort_by_key(|r| std::cmp::Reverse(r.event.at));
    rows.truncate(5);
    rows
}
