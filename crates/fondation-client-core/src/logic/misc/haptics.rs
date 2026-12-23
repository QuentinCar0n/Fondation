//! Which vibration goes with what happened (`Haptics.swift`). All of them are off with the setting
//! `fondation.mobile.haptics`.

/// The lightest first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HapticLevel {
    /// A chip, a toggle, a row, a long press that copies.
    Tap,
    /// From a choice to another one: a tab, a segment.
    Select,
    /// Something firm: send, stop.
    Confirm,
    Success,
    Warning,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HapticMoment {
    Send,
    Stop,
    Approve,
    Decline,
    TurnDone,
    Failure,
    SwitchChoice,
    Swipe,
}

#[uniffi::export]
pub fn haptic_level(moment: HapticMoment) -> HapticLevel {
    match moment {
        HapticMoment::Send | HapticMoment::Stop | HapticMoment::Swipe => HapticLevel::Confirm,
        HapticMoment::Approve | HapticMoment::TurnDone => HapticLevel::Success,
        HapticMoment::Decline => HapticLevel::Warning,
        HapticMoment::Failure => HapticLevel::Error,
        HapticMoment::SwitchChoice => HapticLevel::Select,
    }
}

/// The open thread went from a run state to another one. Stopped by the user: nothing, its button
/// already vibrated.
#[uniffi::export]
pub fn haptic_turn_end(old: String, new: String) -> Option<HapticMoment> {
    let working = |s: &str| {
        matches!(
            s,
            "starting"
                | "running"
                | "compacting"
                | "awaiting_checkpoint"
                | "awaiting_input"
                | "awaiting_approval"
        )
    };
    match new.as_str() {
        _ if !working(&old) => None,
        "idle" | "completed" | "settled" => Some(HapticMoment::TurnDone),
        "failed" | "errored" => Some(HapticMoment::Failure),
        _ => None,
    }
}

/// `mode`: what the answer of an approval sends (`once`, `session`, `deny`).
#[uniffi::export]
pub fn haptic_approval(mode: String) -> HapticMoment {
    match mode.to_lowercase().as_str() {
        "deny" | "decline" | "reject" | "cancel" => HapticMoment::Decline,
        _ => HapticMoment::Approve,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn moment_table() {
        use HapticMoment::*;
        for (moment, level) in [
            (Send, HapticLevel::Confirm),
            (Stop, HapticLevel::Confirm),
            (Swipe, HapticLevel::Confirm),
            (Approve, HapticLevel::Success),
            (TurnDone, HapticLevel::Success),
            (Decline, HapticLevel::Warning),
            (Failure, HapticLevel::Error),
            (SwitchChoice, HapticLevel::Select),
        ] {
            assert_eq!(haptic_level(moment), level);
        }
    }

    #[test]
    fn approval_modes() {
        let m = |s: &str| haptic_approval(s.into());
        assert_eq!(m("once"), HapticMoment::Approve);
        assert_eq!(m("session"), HapticMoment::Approve);
        assert_eq!(m("deny"), HapticMoment::Decline);
        assert_eq!(m("Decline"), HapticMoment::Decline);
    }

    #[test]
    fn turn_end() {
        let e = |a: &str, b: &str| haptic_turn_end(a.into(), b.into());
        assert_eq!(e("running", "idle"), Some(HapticMoment::TurnDone));
        assert_eq!(
            e("awaiting_approval", "completed"),
            Some(HapticMoment::TurnDone)
        );
        assert_eq!(e("running", "failed"), Some(HapticMoment::Failure));
        assert_eq!(e("running", "interrupted"), None);
        assert_eq!(e("running", "awaiting_approval"), None);
        assert_eq!(e("idle", "idle"), None);
    }
}
