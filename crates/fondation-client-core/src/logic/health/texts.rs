//! Texts of the setup, the empty page and the suggestions (`HealthSetup.swift`,
//! `HealthHome.swift`, `HealthPage.swift`).

use super::maths::HealthRange;
use super::metrics::HealthMetric;
use crate::logic::charts::ChartHue;
use crate::logic::machine_words::{machine_word, words};

/// Where the page is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthPlatform {
    /// A phone with Health Connect: it reads and sends.
    Android,
    /// The machine, which has no health data of its own.
    Desktop,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthTextRow {
    pub title: String,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthTexts {
    /// Under the title of the setup.
    pub intro: String,
    /// Three promises.
    pub promises: Vec<HealthTextRow>,
    /// Under "Turn on Health".
    pub next_step: String,
    /// "How sync works": the phone, then the machine.
    pub sync_steps: Vec<HealthTextRow>,
    /// Without any day: "No health data yet".
    pub empty_message: String,
    /// The source before the first sync.
    pub not_synced: String,
    pub delete_title: String,
    pub delete_message: String,
}

#[uniffi::export]
pub fn health_texts(platform: HealthPlatform) -> HealthTexts {
    let row = |title: &str, text: &str| HealthTextRow {
        title: title.into(),
        text: text.into(),
    };
    let phone = platform == HealthPlatform::Android;
    let store = if phone {
        "Health Connect"
    } else {
        "Apple Health"
    };
    let device = if phone { "phone" } else { "iPhone" };
    HealthTexts {
        intro: format!("See your {store} trends in Fondation and ask your agents about them."),
        promises: vec![
            row(
                "Stays on your devices",
                &format!(
                    "Your {device} sends daily totals and averages to your own {mac} over Fondation Connect. Raw samples stay on the phone. Nothing goes to any cloud.",
                    mac = machine_word(None)
                ),
            ),
            row(
                "You choose what agents read",
                "Agents only see the categories you allow below, through a read-only tool. Every read is listed in Accounts.",
            ),
            row(
                "Read only, delete anytime",
                &format!(
                    "Fondation never writes to {store}. Delete the synced data or turn Health off at any time."
                ),
            ),
        ],
        next_step: words(if phone {
            "Next, Android asks which Health Connect types Fondation may read. You can change that later in the settings of Health Connect."
        } else {
            "Then open Fondation on your iPhone, go to Health and connect Apple Health. The Mac has no Health data of its own."
        }),
        sync_steps: if phone {
            vec![
                row(
                    "On this phone",
                    "Connect Health Connect. Only daily totals and averages are computed here.",
                ),
                row(
                    &words("On your Mac"),
                    &words(
                        "Summaries go to your own Mac over Fondation Connect. Nothing goes to any cloud.",
                    ),
                ),
            ]
        } else {
            vec![
                row(
                    "On your iPhone",
                    "Open Fondation, go to Health and connect Apple Health. Then tap Sync now.",
                ),
                row(
                    &words("On this Mac"),
                    "Daily summaries arrive here over Fondation Connect, with charts and trends.",
                ),
            ]
        },
        empty_message: words(if phone {
            "Send daily Health Connect summaries to your Mac."
        } else {
            "Open Fondation on your iPhone, connect Apple Health and tap Sync now."
        }),
        not_synced: if phone {
            "Not synced yet"
        } else {
            "Connect from Fondation on your iPhone"
        }
        .into(),
        delete_title: words("Delete health data on this Mac?"),
        delete_message: format!(
            "Every synced day and the agent read log are removed from this {mac}. {store} on your {device} is not changed.",
            mac = machine_word(None)
        ),
    }
}

/// A question to ask in one tap: `HealthModel::start_chat` with its title, prompt and range.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthPrompt {
    pub title: String,
    pub prompt: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// None: the accent of the app.
    pub hue: Option<ChartHue>,
    pub range: HealthRange,
}

#[uniffi::export]
pub fn health_prompts() -> Vec<HealthPrompt> {
    use HealthRange::{Month, SixMonths};
    [
        (
            "Health summary",
            "Summarize my health over the last month",
            "text.page.fill",
            None,
            Month,
        ),
        (
            "Fitness plan",
            "Create a realistic weekly fitness plan based on my health data",
            "figure.run",
            Some(ChartHue::Green),
            Month,
        ),
        (
            "Sleep check-in",
            "How has my sleep been, and what could improve it?",
            "moon.stars.fill",
            Some(ChartHue::Purple),
            Month,
        ),
        (
            "Heart trends",
            "Explain my resting heart rate and HRV trends",
            "heart.text.square.fill",
            Some(ChartHue::Red),
            SixMonths,
        ),
        (
            "Metabolic health",
            "What do my activity and body measurements say about my metabolic health?",
            "flame.fill",
            Some(ChartHue::Orange),
            SixMonths,
        ),
        (
            "Doctor visit",
            "Prepare questions for my next checkup from my recent data",
            "stethoscope",
            Some(ChartHue::Teal),
            SixMonths,
        ),
    ]
    .map(|(title, prompt, symbol, hue, range)| HealthPrompt {
        title: title.into(),
        prompt: prompt.into(),
        symbol: symbol.into(),
        hue,
        range,
    })
    .into()
}

/// "Ask about this" on the page of a category; its title is the one of the category.
#[uniffi::export]
pub fn health_metric_prompt(metric: HealthMetric, range: HealthRange) -> String {
    format!(
        "Look at my {} over the last {} days. What stands out, and what should I keep an eye on?",
        metric.title().to_lowercase(),
        range.days()
    )
}

/// How many categories the setup allows: "9 of 14 categories allowed".
#[uniffi::export]
pub fn health_allowed_text(count: u32) -> String {
    format!("{count} of 14 categories allowed")
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthChat {
    pub thread_id: String,
    pub title: String,
    pub updated_at_ms: i64,
}

/// The chats started from Health among the active threads, the newest first, without their prefix.
#[uniffi::export]
pub fn health_chats(threads: Vec<HealthChat>) -> Vec<HealthChat> {
    let mut out: Vec<_> = threads
        .into_iter()
        .filter_map(|t| {
            let title = t.title.strip_prefix(super::summary::CHAT_PREFIX)?.into();
            Some(HealthChat { title, ..t })
        })
        .collect();
    out.sort_by_key(|t| std::cmp::Reverse(t.updated_at_ms));
    out
}
