use super::*;

fn running() -> RunState {
    RunState::Running {
        run_id: "r1".into(),
        started_at_ms: 1,
        pending_steers: vec![],
    }
}

fn input<'a>(text: &'a str, state: &'a RunState) -> FollowUpInput<'a> {
    FollowUpInput {
        requested: RequestedMode::Auto,
        setting: FollowUpSetting::Auto,
        text,
        has_attachments: false,
        switches_provider: false,
        from_agent: false,
        can_steer: true,
        state,
    }
}

fn decide(i: &FollowUpInput<'_>) -> (RoutedMode, DecidedBy) {
    let r = route(i, None);
    (r.mode, r.decided_by)
}

#[test]
fn a_correction_word_steers_the_running_turn() {
    let s = running();
    for text in [
        "no, use the other file",
        "Stop",
        "wait. not that one",
        "actually keep the old name",
        "also add a test",
        "and the iPad too",
        "instead, call it twice",
        "Non, pas comme ça",
        "attends, je reprends",
        "pas ça",
        "aussi le Mac",
        "plutôt en bleu",
    ] {
        assert_eq!(
            decide(&input(text, &s)),
            (RoutedMode::Steer, DecidedBy::Rule),
            "{text}"
        );
    }
}

#[test]
fn a_message_without_a_cue_is_queued_because_unsure_means_queue() {
    let s = running();
    for text in [
        "write release notes for the Mac app",
        "notes for tomorrow: call the bank",
        "another idea: dark mode icons",
        "anderson asked about the invoice",
        "stopwatch screen later",
    ] {
        let r = route(&input(text, &s), None);
        assert_eq!(r.mode, RoutedMode::Queue, "{text}");
        assert_eq!(r.decided_by, DecidedBy::Fallback);
        assert_eq!(r.reason, REASON_NEW_TOPIC);
    }
}

#[test]
fn what_cannot_be_steered_is_queued_whatever_the_words() {
    let s = running();
    let mut i = input("no, other file", &s);
    i.can_steer = false;
    assert_eq!(route(&i, None).reason, REASON_CANNOT_STEER);
    let mut i = input("no, other file", &s);
    i.has_attachments = true;
    assert_eq!(route(&i, None).reason, REASON_FILES);
    let mut i = input("no, other file", &s);
    i.switches_provider = true;
    assert_eq!(route(&i, None).reason, REASON_PROVIDER_SWITCH);
    for state in [
        RunState::Starting {
            run_id: "r".into(),
            phase: "p".into(),
            turn_started: false,
            cancel_requested: false,
            started_at_ms: 1,
        },
        RunState::AwaitingCheckpoint {
            run_id: "r".into(),
            started_at_ms: 1,
            provider_completed_at_ms: 2,
            queued_commands: vec![],
        },
    ] {
        let r = route(&input("no, other file", &state), None);
        assert_eq!(
            (r.mode, r.reason.as_str()),
            (RoutedMode::Queue, REASON_NOT_READY)
        );
    }
}

#[test]
fn a_question_card_still_takes_a_steer() {
    let s = RunState::AwaitingInput {
        run_id: "r".into(),
        request_id: "q".into(),
        started_at_ms: 1,
        queued_steers: vec![],
    };
    assert_eq!(decide(&input("also the iPad", &s)).0, RoutedMode::Steer);
}

#[test]
fn agent_messages_always_queue() {
    let s = running();
    let mut i = input("no, stop", &s);
    i.from_agent = true;
    i.requested = RequestedMode::Steer;
    let r = route(&i, None);
    assert_eq!(
        (r.mode, r.reason.as_str()),
        (RoutedMode::Queue, REASON_AGENT)
    );
}

#[test]
fn the_user_choice_and_the_fixed_settings_win_over_the_words() {
    let s = running();
    let mut i = input("no, other file", &s);
    i.requested = RequestedMode::Queue;
    assert_eq!(decide(&i), (RoutedMode::Queue, DecidedBy::User));
    let mut i = input("a new idea", &s);
    i.requested = RequestedMode::Steer;
    assert_eq!(decide(&i), (RoutedMode::Steer, DecidedBy::User));
    let mut i = input("no, other file", &s);
    i.setting = FollowUpSetting::Queue;
    assert_eq!(decide(&i), (RoutedMode::Queue, DecidedBy::User));
    let mut i = input("a new idea", &s);
    i.setting = FollowUpSetting::Steer;
    assert_eq!(decide(&i), (RoutedMode::Steer, DecidedBy::User));
    // An explicit steer the provider cannot take is still queued.
    let mut i = input("a new idea", &s);
    i.requested = RequestedMode::Steer;
    i.can_steer = false;
    assert_eq!(decide(&i), (RoutedMode::Queue, DecidedBy::Rule));
}

#[test]
fn ask_setting_without_a_choice_decides_like_auto() {
    let s = running();
    let mut i = input("also this", &s);
    i.setting = FollowUpSetting::Ask;
    assert_eq!(decide(&i), (RoutedMode::Steer, DecidedBy::Rule));
}

struct AlwaysSteer;
impl FollowUpClassifier for AlwaysSteer {
    fn classify(&self, _: &FollowUpInput<'_>) -> Option<FollowUpRouting> {
        Some(FollowUpRouting::new(
            RoutedMode::Steer,
            DecidedBy::Model,
            REASON_ABOUT_TASK,
        ))
    }
}

#[test]
fn the_classifier_only_answers_what_the_rules_leave_open() {
    let s = running();
    let r = route(&input("check the tests", &s), Some(&AlwaysSteer));
    assert_eq!(r.decided_by, DecidedBy::Model);
    // A hard limit is never overridden by the classifier.
    let mut i = input("check the tests", &s);
    i.can_steer = false;
    assert_eq!(route(&i, Some(&AlwaysSteer)).mode, RoutedMode::Queue);
}

#[test]
fn opposite_flips_what_auto_or_the_setting_would_do_within_the_hard_limits() {
    let s = running();
    let mut i = input("also this", &s);
    i.requested = RequestedMode::Opposite;
    assert_eq!(decide(&i), (RoutedMode::Queue, DecidedBy::User));
    let mut i = input("a new idea", &s);
    i.requested = RequestedMode::Opposite;
    assert_eq!(decide(&i), (RoutedMode::Steer, DecidedBy::User));
    let mut i = input("a new idea", &s);
    i.requested = RequestedMode::Opposite;
    i.setting = FollowUpSetting::Steer;
    assert_eq!(decide(&i), (RoutedMode::Queue, DecidedBy::User));
    let mut i = input("a new idea", &s);
    i.requested = RequestedMode::Opposite;
    i.can_steer = false;
    assert_eq!(decide(&i), (RoutedMode::Queue, DecidedBy::Rule));
}
