//! The guide of the first launch, from the install to a first chat (`SetupProgress.swift`). The
//! state of a step is read from the app, never stored: the guide goes on where the user left it.
//! Only "skipped" and "finished" are kept.

use crate::logic::machine_words::words;
use std::sync::{Arc, Mutex};

use serde_json::Value;

use crate::client::lock;
use crate::logic::state::{DeviceState, StateError};

const COMPLETED: &str = "onboarding.completed";
const IN_PROGRESS: &str = "onboarding.inProgress";
const SKIPPED: &str = "onboarding.skippedSteps";

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SetupStep {
    /// The Fondation service answers.
    Service,
    /// Claude Code or Codex is installed and signed in.
    Agent,
    Project,
    /// Optional.
    Phone,
    FirstChat,
}

const STEPS: [SetupStep; 5] = [
    SetupStep::Service,
    SetupStep::Agent,
    SetupStep::Project,
    SetupStep::Phone,
    SetupStep::FirstChat,
];

impl SetupStep {
    fn wire(self) -> &'static str {
        match self {
            Self::Service => "service",
            Self::Agent => "agent",
            Self::Project => "project",
            Self::Phone => "phone",
            Self::FirstChat => "firstChat",
        }
    }
}

/// What the app knows now.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct SetupFacts {
    pub service_running: bool,
    pub agents_ready: u32,
    pub project_count: u32,
    pub paired_devices: u32,
    pub thread_count: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SetupStepState {
    Done,
    /// To do now.
    Current,
    /// An earlier step comes first.
    Waiting,
    Skipped,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SetupStepView {
    pub step: SetupStep,
    pub state: SetupStepState,
    pub title: String,
    /// Under the title while the step is not done.
    pub hint: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub is_optional: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SetupProgress {
    pub steps: Vec<SetupStepView>,
    /// None: everything is done or skipped.
    pub current: Option<SetupStep>,
    /// The user can chat.
    pub is_ready_to_chat: bool,
    pub done_count: u32,
}

/// `skipped`: `setup_skipped_steps`.
#[uniffi::export]
pub fn setup_progress(facts: SetupFacts, skipped: Vec<SetupStep>) -> SetupProgress {
    let is_done = |step| match step {
        SetupStep::Service => facts.service_running,
        SetupStep::Agent => facts.agents_ready > 0,
        SetupStep::Project => facts.project_count > 0,
        SetupStep::Phone => facts.paired_devices > 0,
        SetupStep::FirstChat => facts.thread_count > 0,
    };
    let current = STEPS
        .into_iter()
        .find(|s| !is_done(*s) && !skipped.contains(s));
    let view = |step| {
        let (title, hint, symbol) = match step {
            SetupStep::Service => (
                "Fondation service",
                "Fondation runs a small service on this Mac that runs your agents.",
                "server.rack",
            ),
            SetupStep::Agent => (
                "Claude Code or Codex",
                "Install one agent and sign in. Fondation uses your own account.",
                "sparkles",
            ),
            SetupStep::Project => (
                "A project folder",
                "Choose the folder your agent works in.",
                "folder",
            ),
            SetupStep::Phone => (
                "Your iPhone (optional)",
                "Scan a code with the Fondation app to follow chats from your phone.",
                "iphone",
            ),
            SetupStep::FirstChat => (
                "Your first chat",
                "Ask your agent something in your project.",
                "bubble.left.and.bubble.right",
            ),
        };
        SetupStepView {
            step,
            state: if is_done(step) {
                SetupStepState::Done
            } else if skipped.contains(&step) {
                SetupStepState::Skipped
            } else if current == Some(step) {
                SetupStepState::Current
            } else {
                SetupStepState::Waiting
            },
            title: title.into(),
            hint: words(hint),
            symbol: symbol.into(),
            is_optional: step == SetupStep::Phone,
        }
    };
    SetupProgress {
        steps: STEPS.map(view).into(),
        current,
        is_ready_to_chat: STEPS[..3].iter().all(|s| is_done(*s)),
        done_count: STEPS.into_iter().filter(|s| is_done(*s)).count() as u32,
    }
}

#[uniffi::export]
pub fn setup_skipped_steps(state: &DeviceState) -> Vec<SetupStep> {
    let Some(Value::Array(list)) = state.pref(SKIPPED) else {
        return vec![];
    };
    STEPS
        .into_iter()
        .filter(|s| list.iter().any(|v| v == s.wire()))
        .collect()
}

#[uniffi::export]
pub fn set_setup_skipped_steps(
    state: &DeviceState,
    steps: Vec<SetupStep>,
) -> Result<(), StateError> {
    let mut names: Vec<&str> = steps.into_iter().map(SetupStep::wire).collect();
    names.sort_unstable();
    names.dedup();
    state.set_pref(SKIPPED, names.into())
}

/// The guide shows: it comes back at the next launch until it is finished.
#[uniffi::export]
pub fn setup_guide_shown(state: &DeviceState) -> Result<(), StateError> {
    if flag(state, COMPLETED) {
        return Ok(());
    }
    state.set_pref(IN_PROGRESS, true.into())
}

/// Finished, or closed for good: only Help > Welcome opens it again.
#[uniffi::export]
pub fn setup_guide_finished(state: &DeviceState) -> Result<(), StateError> {
    state.set_pref(COMPLETED, true.into())?;
    state.set_pref(IN_PROGRESS, false.into())
}

fn flag(state: &DeviceState, key: &str) -> bool {
    state.pref_bool(key).unwrap_or(false)
}

fn shows_at_launch(state: &DeviceState, has_projects: bool) -> bool {
    !flag(state, COMPLETED) && (!has_projects || flag(state, IN_PROGRESS))
}

/// Whether the guide shows at launch. The offline copy of the shell gives a first guess, so the
/// window does not wait for the network; the first live shell settles it, once.
#[derive(uniffi::Object)]
pub struct SetupGuideGate {
    state: Arc<DeviceState>,
    settled: Mutex<bool>,
}

#[uniffi::export]
impl SetupGuideGate {
    #[uniffi::constructor]
    pub fn new(state: Arc<DeviceState>) -> Self {
        SetupGuideGate {
            state,
            settled: Mutex::new(false),
        }
    }

    /// `cached_has_projects`: none without an offline copy.
    pub fn first_guess(&self, cached_has_projects: Option<bool>) -> bool {
        shows_at_launch(&self.state, cached_has_projects.unwrap_or(false))
    }

    /// The live shell came. `None`: keep what is shown.
    pub fn live(&self, has_projects: bool) -> Option<bool> {
        let mut settled = lock(&self.settled);
        (!std::mem::replace(&mut *settled, true))
            .then(|| shows_at_launch(&self.state, has_projects))
    }

    /// The guide was opened on purpose: the live shell leaves it.
    pub fn settle(&self) {
        *lock(&self.settled) = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn progress(facts: [u32; 5], skipped: &[SetupStep]) -> SetupProgress {
        let [
            service,
            agents_ready,
            project_count,
            paired_devices,
            thread_count,
        ] = facts;
        let facts = SetupFacts {
            service_running: service > 0,
            agents_ready,
            project_count,
            paired_devices,
            thread_count,
        };
        setup_progress(facts, skipped.to_vec())
    }
    fn state(p: &SetupProgress, step: SetupStep) -> SetupStepState {
        p.steps.iter().find(|s| s.step == step).unwrap().state
    }

    #[test]
    fn clean_machine_starts_with_the_service() {
        let p = progress([0; 5], &[]);
        assert_eq!(p.current, Some(SetupStep::Service));
        assert_eq!(state(&p, SetupStep::Service), SetupStepState::Current);
        assert_eq!(state(&p, SetupStep::Agent), SetupStepState::Waiting);
        assert!(!p.is_ready_to_chat);
        assert_eq!(p.done_count, 0);
    }

    #[test]
    fn steps_follow_in_order() {
        let current = |f| progress(f, &[]).current;
        assert_eq!(current([1, 0, 0, 0, 0]), Some(SetupStep::Agent));
        assert_eq!(current([1, 1, 0, 0, 0]), Some(SetupStep::Project));
        assert_eq!(current([1, 1, 2, 0, 0]), Some(SetupStep::Phone));
        assert!(progress([1, 1, 2, 0, 0], &[]).is_ready_to_chat);
    }

    #[test]
    fn skipping_the_phone_moves_to_the_first_chat() {
        let p = progress([1, 1, 1, 0, 0], &[SetupStep::Phone]);
        assert_eq!(state(&p, SetupStep::Phone), SetupStepState::Skipped);
        assert_eq!(p.current, Some(SetupStep::FirstChat));
        // Done wins over skipped.
        let p = progress([1, 1, 1, 1, 0], &[SetupStep::Phone]);
        assert_eq!(state(&p, SetupStep::Phone), SetupStepState::Done);
    }

    #[test]
    fn complete_setup_has_no_current_step() {
        let p = progress([1, 2, 1, 1, 3], &[]);
        assert_eq!((p.current, p.done_count), (None, 5));
        let optional: Vec<_> = p.steps.iter().filter(|s| s.is_optional).collect();
        assert_eq!(optional.len(), 1);
        assert_eq!(optional[0].step, SetupStep::Phone);
    }

    #[test]
    fn flags_resume_and_finish() {
        let d = DeviceState::in_memory();
        assert!(shows_at_launch(&d, false));
        // A user with projects who never saw the guide is left alone.
        assert!(!shows_at_launch(&d, true));
        setup_guide_shown(&d).unwrap();
        assert!(shows_at_launch(&d, true));
        setup_guide_finished(&d).unwrap();
        assert!(!shows_at_launch(&d, false) && !flag(&d, IN_PROGRESS));
        // Opened again from Help: not in progress.
        setup_guide_shown(&d).unwrap();
        assert!(!flag(&d, IN_PROGRESS));
    }

    #[test]
    fn skipped_steps_persist() {
        let d = DeviceState::in_memory();
        assert_eq!(setup_skipped_steps(&d), []);
        set_setup_skipped_steps(&d, vec![SetupStep::Phone]).unwrap();
        assert_eq!(setup_skipped_steps(&d), [SetupStep::Phone]);
    }

    #[test]
    fn the_live_shell_settles_the_guess_once() {
        let d = DeviceState::in_memory();
        // The offline copy is of another daemon, with a project.
        let gate = SetupGuideGate::new(d.clone());
        assert!(!gate.first_guess(Some(true)));
        assert_eq!(gate.live(false), Some(true));
        assert_eq!(gate.live(true), None);
        // No copy: shown, then hidden.
        let gate = SetupGuideGate::new(d.clone());
        assert!(gate.first_guess(None));
        assert_eq!(gate.live(true), Some(false));
        // Left half way: shown.
        setup_guide_shown(&d).unwrap();
        let gate = SetupGuideGate::new(d.clone());
        assert!(gate.first_guess(Some(true)));
        assert_eq!(gate.live(true), Some(true));
        // Finished: never.
        setup_guide_finished(&d).unwrap();
        let gate = SetupGuideGate::new(d.clone());
        assert!(!gate.first_guess(None));
        assert_eq!(gate.live(false), Some(false));
        let gate = SetupGuideGate::new(d);
        gate.settle();
        assert_eq!(gate.live(false), None);
    }
}
