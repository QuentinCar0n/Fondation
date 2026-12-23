//! The bots of the attached machine, kept up to date by its live events
//! (`FondationAPI+Bots.swift`), and their Today feeds (`BotProactiveStore`).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use super::calls::stopped_flag;
use super::model::{Bot, BotJournalEntry, BotStatus};
use super::today::{BotNeedsYou, BotTodayFeed, bot_today_feed};
use super::wire::{Obj, list, object};
use crate::logic::plan::is_ok;

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BotsView {
    pub bots: Vec<Bot>,
    pub all_stopped: bool,
    /// The bot that drives the screen.
    pub screen_holder: Option<String>,
}

#[derive(Default)]
struct Bots {
    bots: Vec<Bot>,
    all_stopped: bool,
    screen_holder: Option<String>,
    /// Last action of each bot.
    journal: HashMap<String, BotJournalEntry>,
    generation: u64,
    refresh_asked: bool,
}

impl Bots {
    fn hold(&mut self, holder: Option<String>) {
        for b in &mut self.bots {
            b.screen_holder = holder.clone();
        }
        self.screen_holder = holder;
    }

    fn forget(&mut self, id: &str) {
        self.bots.retain(|b| b.id != id);
        self.journal.remove(id);
        if self.screen_holder.as_deref() == Some(id) {
            self.hold(None);
        }
    }
}

/// What the answer of the list means.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotListAnswer {
    Applied,
    /// A newer request is under way, or the machine changed.
    Stale,
    /// No answer, or a refusal: the list on screen stays. It is not "no bots".
    Failed,
}

/// Read `BotCall::ReadAll` and `BotCall::State` together: at each connection, after a write, and
/// 250 ms after `event` asks for it.
#[derive(Default, uniffi::Object)]
pub struct BotList {
    inner: Mutex<Bots>,
}

impl BotList {
    fn lock(&self) -> MutexGuard<'_, Bots> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl BotList {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn view(&self) -> BotsView {
        let s = self.lock();
        BotsView {
            bots: s.bots.clone(),
            all_stopped: s.all_stopped,
            screen_holder: s.screen_holder.clone(),
        }
    }

    pub fn bot(&self, id: String) -> Option<Bot> {
        self.lock().bots.iter().find(|b| b.id == id).cloned()
    }

    pub fn last_action(&self, bot_id: String) -> Option<BotJournalEntry> {
        self.lock().journal.get(&bot_id).cloned()
    }

    /// Before the list is asked. Give the number back with its answer.
    pub fn begin(&self) -> u64 {
        let mut s = self.lock();
        s.generation += 1;
        s.refresh_asked = false;
        s.generation
    }

    /// The answer of `BotCall::ReadAll`. A 404 is an older machine: no bots.
    pub fn listed(&self, generation: u64, status: u16, body: String) -> BotListAnswer {
        let bots = match status {
            404 => Some(vec![]),
            _ => is_ok(status).then(|| list(&body, Bot::read)).flatten(),
        };
        let Some(bots) = bots else {
            return BotListAnswer::Failed;
        };
        let mut s = self.lock();
        if generation != s.generation {
            return BotListAnswer::Stale;
        }
        if let Some(first) = bots.first() {
            s.screen_holder = first.screen_holder.clone();
        }
        s.bots = bots;
        BotListAnswer::Applied
    }

    /// The answer of `BotCall::State`. False (404): an older machine, read the key
    /// `bots.stopped` instead and give it to `stopped_value`.
    pub fn state_read(&self, status: u16, body: String) -> bool {
        if status == 404 {
            return false;
        }
        let read = |o: Obj| Some((o.bool("stopped"), o.str("screenHolder")));
        if let Some((stopped, holder)) = is_ok(status).then(|| object(&body, read)).flatten() {
            let mut s = self.lock();
            s.all_stopped = stopped.unwrap_or(s.all_stopped);
            s.hold(holder);
        }
        true
    }

    pub fn stopped_value(&self, status: u16, body: String) {
        if let Some(stopped) = stopped_flag(status, &body) {
            self.lock().all_stopped = stopped;
        }
    }

    /// "Stop all bots" or "Resume" was accepted.
    pub fn set_all_stopped(&self, stopped: bool) {
        self.lock().all_stopped = stopped;
    }

    /// A bot the machine answered after `Create`, `Update` or a change of workspace.
    pub fn saved(&self, bot: Bot) {
        let mut s = self.lock();
        match s.bots.iter_mut().find(|b| b.id == bot.id) {
            Some(old) => {
                *old = Bot {
                    // Only the list has these two.
                    pending: bot.pending.or(old.pending),
                    screen_holder: old.screen_holder.clone(),
                    ..bot
                }
            }
            None => s.bots.push(bot),
        }
    }

    /// The bot was deleted.
    pub fn removed(&self, id: String) {
        self.lock().forget(&id);
    }

    /// A live event. True: read the list again in 250 ms (once for several events: `begin` ends
    /// the wait). An event that is not about bots changes nothing.
    pub fn event(&self, json: String) -> bool {
        let refresh = object(&json, |o| {
            let mut s = self.lock();
            match o.str("type")?.as_str() {
                "bot.updated" => {
                    let id = o.str("bot_id")?;
                    if let Some(b) = s.bots.iter_mut().find(|b| b.id == id) {
                        if let Some(status) = o.str("status") {
                            b.status = BotStatus::from_wire(&status);
                        }
                        b.status_reason = o.str("status_reason");
                    }
                    return Some(!std::mem::replace(&mut s.refresh_asked, true));
                }
                "bot.journal" => {
                    let entry = BotJournalEntry::read(o.obj("entry")?)?;
                    let id = o.str("bot_id").unwrap_or_else(|| entry.bot_id.clone());
                    s.journal.insert(id, entry);
                }
                "bot.deleted" => s.forget(&o.str("bot_id").or(o.str("botId"))?),
                "bots.stopped" => s.all_stopped = o.bool("stopped")?,
                "bots.screen" => s.hold(o.str("bot_id")),
                _ => {}
            }
            None
        });
        refresh.unwrap_or(false)
    }

    /// Another machine.
    pub fn reset(&self) {
        let mut s = self.lock();
        *s = Bots {
            generation: s.generation + 1,
            ..Default::default()
        };
    }
}

#[derive(Default)]
struct Feeds {
    feeds: HashMap<String, BotTodayFeed>,
    hidden: HashSet<String>,
    in_flight: HashSet<String>,
}

/// The Today feeds. Every 60 s while connected (2 s after a lost connection), read those of all
/// the bots one after the other.
#[derive(Default, uniffi::Object)]
pub struct BotFeeds {
    inner: Mutex<Feeds>,
}

impl BotFeeds {
    fn lock(&self) -> MutexGuard<'_, Feeds> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl BotFeeds {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn feed(&self, bot_id: String) -> Option<BotTodayFeed> {
        self.lock().feeds.get(&bot_id).cloned()
    }

    /// What waits for the user, without what was just answered.
    pub fn needs_you(&self, bot_id: String) -> Vec<BotNeedsYou> {
        let s = self.lock();
        let all = s.feeds.get(&bot_id).map_or(&[][..], |f| &f.needs_you);
        let shown = all.iter().filter(|n| !s.hidden.contains(&n.key()));
        shown.cloned().collect()
    }

    /// Before `BotCall::Today`. False: one is under way for this bot.
    pub fn begin(&self, bot_id: String) -> bool {
        self.lock().in_flight.insert(bot_id)
    }

    /// The answer. True when the feed changed. A failure keeps the one shown.
    pub fn read(&self, bot_id: String, status: u16, body: String) -> bool {
        let mut s = self.lock();
        s.in_flight.remove(&bot_id);
        let Some(feed) = is_ok(status).then(|| bot_today_feed(body)).flatten() else {
            return false;
        };
        let keys: HashSet<String> = feed.needs_you.iter().map(BotNeedsYou::key).collect();
        s.hidden.retain(|k| keys.contains(k));
        let changed = s.feeds.get(&bot_id) != Some(&feed);
        s.feeds.insert(bot_id, feed);
        changed
    }

    /// The user answers an item: its card leaves at once. Read the feed again afterwards.
    pub fn hide(&self, key: String) {
        self.lock().hidden.insert(key);
    }

    /// The answer did not go through: the card comes back.
    pub fn show_again(&self, key: String) {
        self.lock().hidden.remove(&key);
    }

    /// Only the feeds of these bots stay.
    pub fn keep(&self, bot_ids: Vec<String>) {
        self.lock().feeds.retain(|id, _| bot_ids.contains(id));
    }

    /// Another machine.
    pub fn reset(&self) {
        *self.lock() = Feeds::default();
    }
}

/// A list of bots alone, for a widget or a picker: what cannot be read is left out.
#[uniffi::export]
pub fn bot_list(json: String) -> Vec<Bot> {
    list(&json, Bot::read).unwrap_or_default()
}
