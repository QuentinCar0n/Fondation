//! Texts of "Set up devices" (`DeviceSetup.swift`). The state is in `super::panel`.

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Enum)]
pub enum DeviceCheck {
    #[default]
    Idle,
    Working,
    Ready,
    Failed,
}

/// One step of the setup: device hub, simulators, agent access.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceSetupView {
    /// 0 to 2.
    pub step: u32,
    /// Names of the three steps.
    pub steps: Vec<String>,
    pub text: String,
    /// None once the step is ready, and for the last step, which shows the switch of the machine
    /// setting `devices.agent_access` (on when it was never set).
    pub button: Option<String>,
    pub check: DeviceCheck,
    /// Beside the button.
    pub status: Option<String>,
    /// Under it.
    pub notes: Vec<String>,
    /// "Continue" is on.
    pub can_continue: bool,
}

pub(crate) fn setup_view(
    step: u32,
    hub: DeviceCheck,
    simulators: DeviceCheck,
    machine: &str,
    count: u32,
) -> DeviceSetupView {
    let check = [hub, simulators, DeviceCheck::Ready][step.min(2) as usize];
    let (text, buttons, working) = match step {
        0 => (
            "Fondation runs the device hub inside its daemon on This machine. Nothing is installed.",
            Some(("Enable device hub", "Retry")),
            "Starting device hub…",
        ),
        1 => (
            "Checks that simctl answers and lists the iOS simulators on This machine. No simulator is started.",
            Some(("Check simulator support", "Check again")),
            "Checking…",
        ),
        _ => (
            "Agents can open apps, tap and take screenshots on running simulators.",
            None,
            "",
        ),
    };
    let notes: Vec<String> = match (step, check) {
        (0, DeviceCheck::Ready) => vec!["Device hub is ready.".into()],
        (0, DeviceCheck::Failed) => vec![
            "Check the host connection and network access, then retry. Your device settings are saved.".into(),
        ],
        (1, DeviceCheck::Ready) => vec![
            format!("Xcode and iOS Simulator are available on {machine}."),
            format!("{count} simulator{} found.", if count == 1 { "" } else { "s" }),
        ],
        (2, _) => vec![
            "Leave this off to keep manual device controls without giving agents access.".into(),
        ],
        _ => vec![],
    };
    DeviceSetupView {
        step,
        steps: ["Device hub", "Simulators", "Agent access"]
            .map(Into::into)
            .into(),
        text: text.into(),
        button: buttons
            .filter(|_| check != DeviceCheck::Ready)
            .map(|(first, again)| match check {
                DeviceCheck::Failed => again.into(),
                _ => first.into(),
            }),
        status: match check {
            _ if step >= 2 => None,
            DeviceCheck::Idle => None,
            DeviceCheck::Working => Some(working.into()),
            DeviceCheck::Ready => Some("Ready".into()),
            DeviceCheck::Failed => Some("Device support could not start.".into()),
        },
        notes,
        can_continue: check == DeviceCheck::Ready,
        check,
    }
}

/// Written from `DeviceSetup.swift`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_step_has_its_words() {
        use DeviceCheck::*;
        let v = setup_view(0, Idle, Idle, "Studio", 0);
        assert_eq!(
            (v.button.as_deref(), v.can_continue),
            (Some("Enable device hub"), false)
        );
        let v = setup_view(0, Failed, Idle, "Studio", 0);
        assert_eq!(v.button.as_deref(), Some("Retry"));
        assert_eq!(v.status.as_deref(), Some("Device support could not start."));
        let v = setup_view(1, Ready, Working, "Studio", 0);
        assert_eq!(v.status.as_deref(), Some("Checking…"));
        let v = setup_view(1, Ready, Ready, "Studio", 1);
        assert_eq!(v.notes[1], "1 simulator found.");
        assert!(v.can_continue && v.button.is_none());
        assert!(setup_view(2, Ready, Ready, "Studio", 1).can_continue);
    }
}
