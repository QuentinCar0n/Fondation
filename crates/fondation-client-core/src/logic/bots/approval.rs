//! The page of a bot in its home thread: the cards it waits on, what it does now, and what a card
//! says (`BotPageText.swift`, `BotStatusWord.swift`, `BotGoCounter.swift`). A card itself is
//! [`crate::logic::approvals`].

use std::sync::Arc;

use serde_json::json;

use super::model::{Bot, BotStatus};
use super::settings::{BotSettingsChange, bot_settings_patch};
use super::words::{bot_app_name, bundle_id_in};
use crate::logic::approvals::card::humanize_bot_action;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;
use crate::logic::swift_text::{longer_than, prefix};
use crate::logic::timeline::{Item, Thread, TimelineModel, Type};

/// What the bot page takes from the timeline of its home thread.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct BotPage {
    /// Items of the approval cards still open, oldest first.
    pub open_cards: Vec<String>,
    /// "Reading invoices", in the header while it works; none: the status word shows.
    pub current_action: Option<String>,
}

/// Empty when the timeline is of another thread.
#[uniffi::export]
pub fn bot_page(timeline: &TimelineModel, bot: Bot) -> BotPage {
    let (thread, items) = timeline.loaded();
    page(&thread, &items, &bot)
}

pub(super) fn page(thread: &Thread, items: &[Arc<Item>], bot: &Bot) -> BotPage {
    if thread.id != bot.home_thread_id {
        return BotPage::default();
    }
    let waits = thread.run_state.is_awaiting_input() || bot.status == BotStatus::WaitingApproval;
    let is_open = |i: &&Arc<Item>| {
        i.is(Type::ApprovalRequest) && i.kind.request_id.is_some() && i.kind.decision.is_none()
    };
    let open = items.iter().filter(|_| waits).filter(is_open);
    BotPage {
        open_cards: open.map(|i| i.id.clone()).collect(),
        current_action: current_action(thread, items, bot),
    }
}

/// The last step of the turn, while it runs.
fn current_action(thread: &Thread, items: &[Arc<Item>], bot: &Bot) -> Option<String> {
    if bot.status != BotStatus::Working {
        return None;
    }
    let run = thread.run_state.run_id.as_ref();
    let last = items.iter().rfind(|i| run.is_none_or(|r| *r == i.run_id))?;
    if matches!(
        last.kind.ty,
        Type::UserMessage
            | Type::AssistantMessage
            | Type::ApprovalRequest
            | Type::UserInputRequest
            | Type::Error
            | Type::SystemNotice
    ) {
        return None;
    }
    let status = last.kind.status.as_deref().unwrap_or("").to_lowercase();
    let active = last.is_streaming()
        || matches!(
            status.as_str(),
            "in_progress" | "inprogress" | "running" | "active" | "started" | "pending"
        );
    let kind = &last.kind;
    let raw = kind
        .title
        .as_ref()
        .or(kind.summary.as_ref())
        .or(kind.name.as_ref())?;
    let raw = swift::trim(raw);
    if !active || raw.is_empty() {
        return None;
    }
    let line = humanize_bot_action(raw.split(swift::is_newline).next().unwrap_or(raw).into());
    Some(if longer_than(&line, 60) {
        format!("{}…", prefix(&line, 59))
    } else {
        line
    })
}

/// The words of the card of a bot.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotCardWords {
    /// The last thing the bot said in this turn before the card, else the action in plain words.
    pub message: String,
    /// The app it acts in, a bundle id.
    pub app: Option<String>,
    /// "TextEdit is new for Ops".
    pub new_app: Option<String>,
    /// The app is one the bot may use: a Go is then not counted.
    pub already_allowed: bool,
}

/// None for an item that is not in the timeline.
#[uniffi::export]
pub fn bot_card_words(timeline: &TimelineModel, item_id: String, bot: Bot) -> Option<BotCardWords> {
    let (_, items) = timeline.loaded();
    let card = items.iter().find(|i| i.id == item_id)?;
    Some(card_words(card, &items, &bot))
}

pub(super) fn card_words(card: &Item, items: &[Arc<Item>], bot: &Bot) -> BotCardWords {
    let said = items.iter().rfind(|i| {
        i.run_id == card.run_id
            && i.is(Type::AssistantMessage)
            && i.ordinal < card.ordinal
            && !swift::trim(i.text()).is_empty()
    });
    let kind = &card.kind;
    let message = said.map_or_else(
        || {
            let action = kind
                .command
                .as_ref()
                .or(kind.title.as_ref())
                .or(kind.name.as_ref());
            humanize_bot_action(action.map_or("Approve an action".into(), Clone::clone))
        },
        |i| swift::trim(i.text()).into(),
    );
    let texts = [&kind.title, &kind.command, &kind.name];
    let app = texts.into_iter().flatten().find_map(|t| bundle_id_in(t));
    // Bundle ids compare without case, as on the machine.
    let allowed = |app: &String| {
        let list = bot.policy.allowed_apps.iter();
        list.map(|a| a.to_lowercase())
            .any(|a| a == app.to_lowercase())
    };
    let already_allowed = app.as_ref().is_some_and(allowed);
    BotCardWords {
        message,
        new_app: app
            .clone()
            .filter(|_| !already_allowed)
            .map(|a| format!("{} is new for {}", bot_app_name(a), bot.name)),
        already_allowed,
        app,
    }
}

// ---- "Always allow" ----

/// Two Go on the same app for the same bot, and the thread offers to allow the app for good.
const GO_THRESHOLD: i64 = 2;

fn keys(bot_id: &str, bundle_id: &str) -> (String, String) {
    let app = bundle_id.to_lowercase();
    (
        format!("fondation.bot.go.{bot_id}.{app}"),
        format!("fondation.bot.alwaysAllow.{bot_id}.{app}"),
    )
}

/// A Go was accepted by the machine. True: this card now carries the offer. The count stays on
/// the device.
#[uniffi::export]
pub fn record_bot_go(
    state: &DeviceState,
    bot_id: String,
    bundle_id: String,
    request_id: String,
    already_allowed: bool,
) -> Result<bool, StateError> {
    if already_allowed || bot_id.is_empty() || bundle_id.is_empty() {
        return Ok(false);
    }
    let (count, offer) = keys(&bot_id, &bundle_id);
    let n = state.pref(&count).and_then(|v| v.as_i64()).unwrap_or(0) + 1;
    state.set_pref(&count, json!(n))?;
    if n < GO_THRESHOLD {
        return Ok(false);
    }
    state.set_pref(&offer, json!(request_id))?;
    Ok(true)
}

/// The line under an answered card.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotAlwaysAllow {
    /// "TextEdit approved twice.", followed by the link.
    pub text: String,
    pub link: String,
    /// "Adds TextEdit to the apps this bot may use".
    pub hint: String,
}

/// None when this card has no offer.
#[uniffi::export]
pub fn bot_always_allow(
    state: &DeviceState,
    bot_id: String,
    bundle_id: String,
    request_id: String,
    already_allowed: bool,
) -> Option<BotAlwaysAllow> {
    let offered = state.pref(&keys(&bot_id, &bundle_id).1)?;
    let name = bot_app_name(bundle_id);
    (!already_allowed && offered.as_str() == Some(&request_id)).then(|| BotAlwaysAllow {
        text: format!("{name} approved twice."),
        link: "Always allow".into(),
        hint: format!("Adds {name} to the apps this bot may use"),
    })
}

/// The app was allowed, or the user said no: nothing is counted and nothing offered any more.
#[uniffi::export]
pub fn reset_bot_go(
    state: &DeviceState,
    bot_id: String,
    bundle_id: String,
) -> Result<(), StateError> {
    let (count, offer) = keys(&bot_id, &bundle_id);
    state.remove_pref(&count)?;
    state.remove_pref(&offer)
}

/// The body of `BotCall::Update` that allows an app for good; none when it is allowed already.
/// `fresh`: the bot read again just before (`BotCall::Detail`). When it cannot be read, say
/// "Could not read the bot from the daemon" and change nothing.
#[uniffi::export]
pub fn allow_bot_app_patch(fresh: Bot, bundle_id: String) -> Option<String> {
    bot_settings_patch(BotSettingsChange::AddApp { bundle_id }, fresh, "~".into())
}
