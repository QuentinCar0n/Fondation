//! One vocabulary for threads, bots, widgets and notifications (`FStatus.swift`).

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FondationStatus {
    /// Waits on the user. The only amber.
    NeedsYou,
    Working,
    /// Bots say "Sleeping"; a thread at rest shows nothing.
    Idle,
    Paused,
    Failed,
    Done,
    Stopped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum StatusTone {
    NeedsYou,
    Primary,
    Secondary,
    Danger,
    Success,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct StatusView {
    pub label: String,
    /// SF Symbol of the Apple apps, so that a status reads by shape too.
    pub symbol: String,
    pub tone: StatusTone,
}

#[uniffi::export]
pub fn status_view(status: FondationStatus) -> StatusView {
    use FondationStatus::*;
    let (label, symbol, tone) = match status {
        NeedsYou => ("Needs you", "hand.raised.fill", StatusTone::NeedsYou),
        Working => ("Working", "circle.dotted", StatusTone::Primary),
        Idle => ("Sleeping", "moon.zzz", StatusTone::Secondary),
        Paused => ("Paused", "pause.circle", StatusTone::Secondary),
        Failed => (
            "Failed",
            "exclamationmark.triangle.fill",
            StatusTone::Danger,
        ),
        Done => ("Done", "checkmark.circle", StatusTone::Success),
        Stopped => ("Stopped", "stop.circle", StatusTone::Danger),
    };
    StatusView {
        label: label.into(),
        symbol: symbol.into(),
        tone,
    }
}

/// The amber of "Needs you" and the text on it, 0xRRGGBB: at least 4.5 to 1 on every background.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct NeedsYouColors {
    pub fill: u32,
    pub on_fill: u32,
}

#[uniffi::export]
pub fn needs_you_colors(dark: bool) -> NeedsYouColors {
    if dark {
        NeedsYouColors {
            fill: 0xE0A030,
            on_fill: 0x1F1400,
        }
    } else {
        NeedsYouColors {
            fill: 0x9C5B00,
            on_fill: 0xFFFFFF,
        }
    }
}

/// `None`: a status this version does not know.
#[uniffi::export]
pub fn status_of_bot_word(bot_status: String) -> Option<FondationStatus> {
    Some(match bot_status.as_str() {
        "idle" => FondationStatus::Idle,
        "working" => FondationStatus::Working,
        "waiting_approval" | "blocked" => FondationStatus::NeedsYou,
        "paused" => FondationStatus::Paused,
        "stopped" => FondationStatus::Stopped,
        _ => return None,
    })
}

/// A phase this version does not know is still under way.
#[uniffi::export]
pub fn status_of_turn(phase: String) -> FondationStatus {
    match phase.as_str() {
        "awaiting_input" | "awaiting_approval" | "waiting_for_approval" | "waiting_for_input" => {
            FondationStatus::NeedsYou
        }
        "completed" | "idle" | "settled" => FondationStatus::Done,
        "failed" | "error" | "errored" => FondationStatus::Failed,
        "cancelled" | "stopped" => FondationStatus::Stopped,
        "paused_usage_limit" => FondationStatus::Paused,
        _ => FondationStatus::Working,
    }
}

/// A bot from all the app knows: `waiting` when an approval or a question waits, `all_stopped`
/// when every bot was stopped at once.
#[uniffi::export]
pub fn status_of_bot(bot_status: String, waiting: bool, all_stopped: bool) -> FondationStatus {
    match status_of_bot_word(bot_status) {
        Some(FondationStatus::NeedsYou) => FondationStatus::NeedsYou,
        _ if waiting => FondationStatus::NeedsYou,
        _ if all_stopped => FondationStatus::Paused,
        Some(FondationStatus::Paused | FondationStatus::Stopped) => FondationStatus::Paused,
        Some(FondationStatus::Working) => FondationStatus::Working,
        _ => FondationStatus::Idle,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use FondationStatus::*;

    const ALL: [FondationStatus; 7] = [NeedsYou, Working, Idle, Paused, Failed, Done, Stopped];

    #[test]
    fn tone_of_each_status() {
        let tone = |s| status_view(s).tone;
        assert_eq!(tone(NeedsYou), StatusTone::NeedsYou);
        assert_eq!(tone(Failed), StatusTone::Danger);
        assert_eq!(tone(Done), StatusTone::Success);
        assert_eq!(tone(Idle), StatusTone::Secondary);
        let amber = ALL.into_iter().filter(|s| tone(*s) == StatusTone::NeedsYou);
        assert_eq!(amber.count(), 1);
    }

    #[test]
    fn bot_statuses_use_the_shared_words() {
        let bot = |s: &str, w, a| status_of_bot(s.into(), w, a);
        assert_eq!(bot("blocked", false, false), NeedsYou);
        assert_eq!(bot("idle", true, false), NeedsYou);
        assert_eq!(bot("working", false, true), Paused);
        assert_eq!(bot("stopped", false, false), Paused);
        assert_eq!(
            status_of_bot_word("waiting_approval".into()),
            Some(NeedsYou)
        );
        assert_eq!(status_of_bot_word("x".into()), None);
    }

    /// The cases of `FStatusTests` of the widget package.
    #[test]
    fn turn_phases() {
        for (phase, status) in [
            ("awaiting_approval", NeedsYou),
            ("waiting_for_input", NeedsYou),
            ("completed", Done),
            ("settled", Done),
            ("errored", Failed),
            ("cancelled", Stopped),
            ("paused_usage_limit", Paused),
            ("running", Working),
            ("from_the_future", Working),
        ] {
            assert_eq!(status_of_turn(phase.into()), status, "{phase}");
        }
    }
}
