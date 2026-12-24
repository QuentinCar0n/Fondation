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
        last_message_waits: false,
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

/// The same meaning in the two languages, with a filler word and with a curly apostrophe.
#[test]
fn common_corrections_steer_in_both_languages() {
    let s = running();
    for pair in [
        ["Stop, not this file", "Arrête, pas ce fichier"],
        ["Wait, I check", "Attendez, je vérifie"],
        ["And the iPad too", "Et l'iPad aussi"],
        ["But keep the tests", "Mais garde les tests"],
        ["Don’t touch that file", "Ne touche pas à ce fichier"],
        ["Do not use the old API", "N’utilise pas l'ancienne API"],
        ["Um, no", "Euh, non"],
        ["Ok but in French", "Bon, mais en français"],
    ] {
        for text in pair {
            assert_eq!(
                decide(&input(text, &s)),
                (RoutedMode::Steer, DecidedBy::Rule),
                "{text}"
            );
        }
    }
    for text in [
        "Butter the docs",
        "Etude de marché",
        "Nettoie le dossier",
        "Ok",
    ] {
        assert_eq!(decide(&input(text, &s)).0, RoutedMode::Queue, "{text}");
    }
}

/// A new topic that opens with a cue word and says "not now" waits for its own turn.
#[test]
fn a_topic_for_later_is_queued() {
    let s = running();
    for text in [
        "No rush, later update the readme",
        "And tomorrow remind me to call the bank",
        "Non urgent : range le dossier",
        "Et demain, prépare la démo",
        "Pas urgent, mais ajoute une icône",
    ] {
        let r = route(&input(text, &s), None);
        assert_eq!(
            (r.mode, r.decided_by),
            (RoutedMode::Queue, DecidedBy::Fallback),
            "{text}"
        );
    }
}

/// The rules read the words of the person, not the quote or the chip the apps put before them.
#[test]
fn a_quote_or_a_chip_before_the_words_changes_nothing() {
    let s = running();
    let quote = "[Assistant quote](fondation-citation://v1/e/t/m?text=I%20edit%20a.rs&comment=)";
    let chip = "[Context: Terminal 1](fondation-context://v1/ctx_1?d=eyJhIjoxfQ)";
    for before in [
        "> I edit a.rs\n> now\n\n".to_string(),
        format!("{quote}\n\n"),
        format!("{chip}\n{quote}\n\n"),
    ] {
        let steered = format!("{before}No, not that");
        assert_eq!(
            decide(&input(&steered, &s)).0,
            RoutedMode::Steer,
            "{before}"
        );
        let queued = format!("{before}Write the changelog");
        assert_eq!(decide(&input(&queued, &s)).0, RoutedMode::Queue, "{before}");
    }
    let commented = quote.replace("comment=", "comment=No%2C%20b.rs");
    assert_eq!(decide(&input(&commented, &s)).0, RoutedMode::Steer);
    // A quote alone says nothing.
    assert_eq!(decide(&input(quote, &s)).0, RoutedMode::Queue);
}

/// "Write the changelog" waits, then "No, in French": the correction waits with it. A stop, or an
/// answer to a passage of the agent, is still for the running turn.
#[test]
fn a_correction_follows_the_message_that_waits() {
    let s = running();
    let waits = |text| {
        let mut i = input(text, &s);
        i.last_message_waits = true;
        route(&i, None)
    };
    let r = waits("No, in French");
    assert_eq!(
        (r.mode, r.reason.as_str()),
        (RoutedMode::Queue, REASON_CORRECTS_WAITING)
    );
    assert_eq!(waits("Stop, wrong file").mode, RoutedMode::Steer);
    assert_eq!(waits("> I edit a.rs\n\nNo, b.rs").mode, RoutedMode::Steer);
    let mut i = input("No, in French", &s);
    i.last_message_waits = true;
    i.requested = RequestedMode::Opposite;
    assert_eq!(decide(&i), (RoutedMode::Steer, DecidedBy::User));
}

/// Command-Return with "Always queue": a file, another provider or an agent that takes no steer
/// still waits.
#[test]
fn opposite_of_always_queue_keeps_the_hard_limits() {
    let s = running();
    let mut i = input("use this one", &s);
    i.requested = RequestedMode::Opposite;
    i.setting = FollowUpSetting::Queue;
    assert_eq!(decide(&i), (RoutedMode::Steer, DecidedBy::User));
    i.has_attachments = true;
    assert_eq!(route(&i, None).reason, REASON_FILES);
    i.has_attachments = false;
    i.can_steer = false;
    assert_eq!(route(&i, None).reason, REASON_CANNOT_STEER);
}

#[test]
fn a_correction_sent_while_the_turn_starts_goes_to_it_once_it_runs() {
    let starting = RunState::Starting {
        run_id: "r".into(),
        phase: "p".into(),
        turn_started: false,
        cancel_requested: false,
        started_at_ms: 1,
    };
    let then = |text: &str, setting, state: &RunState| {
        let mut i = input(text, state);
        i.setting = setting;
        route_once_running(&i).map(|r| r.mode)
    };
    use FollowUpSetting::*;
    assert_eq!(then("No, b.rs", Auto, &starting), Some(RoutedMode::Steer));
    assert_eq!(then("a task", Steer, &starting), Some(RoutedMode::Steer));
    assert_eq!(then("a task", Auto, &starting), None);
    assert_eq!(then("No, b.rs", Queue, &starting), None);
    assert_eq!(then("No, b.rs", Auto, &running()), None);
}
