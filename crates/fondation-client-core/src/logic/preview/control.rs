//! Who drives the page, in words.

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PreviewController {
    Agent,
    You,
    AnotherViewer,
    Unclaimed,
}

/// Who drives, for the phone's floating bar.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PreviewDriveMode {
    Connecting,
    ReadOnly,
    Agent,
    Watching,
    OtherViewer,
    You,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewDrive {
    pub mode: PreviewDriveMode,
    /// Of the row above the page: "Agent has control".
    pub label: String,
    /// Of the bar: "Agent is driving".
    pub title: String,
    pub detail: Option<String>,
    /// "Take control" shows.
    pub offers_take: bool,
    /// And is on.
    pub can_take: bool,
    /// "Release control", "Give back to agent".
    pub offers_release: bool,
    /// What a tap says while someone only watches, for 1.6 s. The page does not get the tap.
    pub watch_hint: String,
}

/// `controller`: none before the first message.
pub(crate) fn drive(controller: Option<PreviewController>, can_operate: bool) -> PreviewDrive {
    use PreviewDriveMode::*;
    let mode = match controller {
        None => Connecting,
        Some(_) if !can_operate => ReadOnly,
        Some(PreviewController::You) => You,
        Some(PreviewController::Agent) => Agent,
        Some(PreviewController::AnotherViewer) => OtherViewer,
        Some(PreviewController::Unclaimed) => Watching,
    };
    let (label, title) = match mode {
        Connecting => ("Connecting...", "Connecting..."),
        ReadOnly => ("Read-only", "Read-only"),
        Agent => ("Agent has control", "Agent is driving"),
        Watching => ("Watching", "Watching"),
        OtherViewer => ("Another viewer has control", "Another viewer is driving"),
        You => ("You have control", "You're driving"),
    };
    let detail = match mode {
        Connecting => None,
        Agent | Watching => Some("Take control to use the page"),
        OtherViewer | ReadOnly => Some("You can only watch"),
        You => Some("Taps go to the page"),
    };
    PreviewDrive {
        mode,
        label: label.into(),
        title: title.into(),
        detail: detail.map(Into::into),
        offers_take: matches!(mode, Agent | Watching | OtherViewer),
        can_take: matches!(mode, Agent | Watching),
        offers_release: mode == You,
        watch_hint: if matches!(mode, OtherViewer | ReadOnly) {
            "You can only watch this tab"
        } else {
            "Take control to interact"
        }
        .into(),
    }
}

/// Vibration when the driver changes; a tap that only the watcher sees is a warning.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PreviewDriveHaptic {
    Confirm,
    Tap,
    Select,
}

#[uniffi::export]
pub fn preview_drive_haptic(
    old: PreviewDriveMode,
    new: PreviewDriveMode,
) -> Option<PreviewDriveHaptic> {
    use PreviewDriveMode::*;
    match (old, new) {
        _ if old == new => None,
        (_, You) => Some(PreviewDriveHaptic::Confirm),
        (You, _) => Some(PreviewDriveHaptic::Tap),
        (Connecting, _) => None,
        (_, Agent) => Some(PreviewDriveHaptic::Select),
        _ => None,
    }
}

/// Written from `PreviewStreamControlState` and `PreviewDriveMode`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn who_drives_is_said_twice() {
        let d = drive(None, false);
        assert_eq!((d.mode, d.detail), (PreviewDriveMode::Connecting, None));
        let d = drive(Some(PreviewController::You), false);
        assert_eq!((d.label.as_str(), d.offers_release), ("Read-only", false));
        assert_eq!(d.watch_hint, "You can only watch this tab");
        let d = drive(Some(PreviewController::AnotherViewer), true);
        assert!(d.offers_take && !d.can_take);
        assert_eq!(d.title, "Another viewer is driving");
        let d = drive(Some(PreviewController::You), true);
        assert_eq!(
            (d.label.as_str(), d.offers_release),
            ("You have control", true)
        );
        let d = drive(Some(PreviewController::Unclaimed), true);
        assert_eq!((d.title.as_str(), d.can_take), ("Watching", true));
    }

    #[test]
    fn changes_vibrate() {
        use PreviewDriveMode::*;
        let h = preview_drive_haptic;
        assert_eq!(h(Watching, You), Some(PreviewDriveHaptic::Confirm));
        assert_eq!(h(You, Agent), Some(PreviewDriveHaptic::Tap));
        assert_eq!(h(Watching, Agent), Some(PreviewDriveHaptic::Select));
        assert_eq!(h(Connecting, Agent), None);
        assert_eq!(h(Agent, Watching), None);
    }
}
