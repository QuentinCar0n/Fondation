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
        "actually no, keep the old name",
        "also add a test for that",
        "and on the iPad, do the same there",
        "instead, call it twice",
        "Non, pas comme ça",
        "attends, je reprends",
        "pas ça",
        "aussi ici",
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
    assert_eq!(decide(&input("no, the iPad", &s)).0, RoutedMode::Steer);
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
        ["And do this", "Et fais ça"],
        ["But don't drop the tests", "Mais ne supprime pas les tests"],
        ["Don’t touch that file", "Ne touche pas à ce fichier"],
        ["Do not use the old API", "N’utilise pas l'ancienne API"],
        ["Um, no", "Euh, non"],
        ["Ok but not that", "Bon, mais pas ça"],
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

/// The openings of a correction, however they are typed: capitals, no accent, either apostrophe.
#[test]
fn a_correction_steers_however_it_is_typed() {
    let s = running();
    for text in [
        "YOU FORGOT the tests",
        "Tu as oublié les tests",
        "tu as oublie les tests",
        "T’as oublié les tests",
        "That’s not the file",
        "thats not the file",
        "C’est pas le bon fichier",
        "C'ETAIT PAS CA",
        "Pas la, plus haut",
        "Je voulais dire le Mac",
        "Never mind the icons",
        "Please don't touch it",
        "S’il te plaît, arrête",
        "Oh ok, wrong branch",
        "Mauvaise branche",
        "Use tabs rather than spaces",
        "Mets un lien au lieu d’un bouton",
        "Mets-en un aussi ici",
        "Ajoute aussi un test là",
        "Do it on the iPad too, not only here",
        "Non, mets-le après le titre",
        "Non, prends celui d'après",
        "Revert that last change",
        "Annule ta dernière modif",
        "T'as pas mis les accents",
        "I said French, not English",
        "Nan, laisse comme c'était",
        "C'est trop gros, réduis un peu",
        // The accent written after its letter, as in a text copied from a file name.
        "Arre\u{302}te",
    ] {
        assert_eq!(decide(&input(text, &s)).0, RoutedMode::Steer, "{text}");
    }
}

/// Another subject, or "not now", wins over every cue, and a cue in a long message says too little.
#[test]
fn another_subject_wins_over_a_correction_word() {
    let s = running();
    for text in [
        "And next, fix the login bug",
        "Et après, corrige la connexion",
        "Et apres ca ouvre une pull request",
        "Et puis déploie",
        "Sinon, on en est où du site ?",
        "Mais au fait, tu as vu le mail ?",
        "Actually, by the way, who owns the domain?",
        "But look at the invoice tomorrow",
        "Also, what does the cache do?",
        "Et comment on publie ?",
        "And could you order the invoices by date?",
        "En fait j'ai une autre question",
        "Also I need a logo",
        "But before I forget, renew the domain",
        "Mais garde les tests",
        "Oublie pas de réserver la salle",
        "N’oublie pas de réserver la salle",
        "Don't forget to book the room",
        "No idea if you saw it, but Paul sent a new spec",
        "Actually, different topic: can you translate the landing page?",
        "En fait, autre sujet : tu peux traduire la page d'accueil ?",
        "Et tant que j'y pense, la page confidentialité est à mettre à jour",
        "Regarde aussi le rapport de crash",
        "Which database should we use instead?",
        "Write a page that explains to new people why the team chose Postgres instead of MySQL",
    ] {
        assert_eq!(decide(&input(text, &s)).0, RoutedMode::Queue, "{text}");
    }
}

/// A stop word is for the running turn, whatever comes after it.
#[test]
fn a_stop_word_wins_over_everything() {
    let s = running();
    for text in [
        "Stop, then use the other file",
        "Wait, and after that ask me",
        "Arrête, on verra demain",
        "Attends, rien à voir avec ça",
        "Mais arrête, et ensuite explique",
    ] {
        assert_eq!(decide(&input(text, &s)).0, RoutedMode::Steer, "{text}");
    }
}

/// 80 realistic messages, in English and in French (#11). None about another subject, or for later, may enter
/// the running turn.
#[test]
fn realistic_messages_go_where_they_belong() {
    let s = running();
    let wrong = |rows: &[[&'static str; 2]], right| -> Vec<&'static str> {
        let all = rows.iter().flatten().copied();
        all.filter(|t| decide(&input(t, &s)).0 != right).collect()
    };
    assert_eq!(wrong(OTHER_SUBJECT, RoutedMode::Queue), [""; 0]);
    // Nothing in these surely says that they are about the running task: unsure means Queue.
    let unsure = [
        "Actually, keep the old name",
        "En fait, garde l'ancien nom",
        "Please keep the old API working",
        "Garde l'ancienne API s'il te plaît",
        "The file is in src/lib, not src/app",
        "Le fichier est dans src/lib, pas dans src/app",
        "Can you also update the README?",
        "Tu peux aussi mettre à jour le README ?",
        "And do the same for the settings screen",
        "Et fais pareil pour l'écran des réglages",
    ];
    assert_eq!(wrong(RUNNING_TASK, RoutedMode::Steer), unsure);
}

const RUNNING_TASK: &[[&str; 2]] = &[
    ["No, use the other file", "Non, utilise l'autre fichier"],
    [
        "Wait, that's the wrong branch",
        "Attends, c'est la mauvaise branche",
    ],
    [
        "Stop, you're editing the wrong file",
        "Arrête, tu modifies le mauvais fichier",
    ],
    ["Actually, keep the old name", "En fait, garde l'ancien nom"],
    ["Also add a test for that", "Ajoute aussi un test pour ça"],
    ["Don't touch the migrations", "Ne touche pas aux migrations"],
    ["Use Postgres instead", "Utilise plutôt Postgres"],
    [
        "I meant the iPhone app, not the Mac",
        "Je voulais dire l'app iPhone, pas le Mac",
    ],
    ["You forgot the iPad", "Tu as oublié l'iPad"],
    [
        "Make it blue instead of green",
        "Mets-le en bleu plutôt qu'en vert",
    ],
    [
        "Please keep the old API working",
        "Garde l'ancienne API s'il te plaît",
    ],
    ["That's not what I asked", "C'est pas ce que j'ai demandé"],
    [
        "The file is in src/lib, not src/app",
        "Le fichier est dans src/lib, pas dans src/app",
    ],
    [
        "Can you also update the README?",
        "Tu peux aussi mettre à jour le README ?",
    ],
    [
        "It still fails with the same error",
        "Ça échoue encore avec la même erreur",
    ],
    [
        "Skip the tests for now",
        "Laisse tomber les tests pour l'instant",
    ],
    ["Just do the first one", "Fais juste le premier"],
    [
        "Never mind the icons, only fix the layout",
        "Oublie les icônes, corrige seulement la mise en page",
    ],
    [
        "And do the same for the settings screen",
        "Et fais pareil pour l'écran des réglages",
    ],
    ["Not there, in the header", "Pas là, dans l'en-tête"],
];

const OTHER_SUBJECT: &[[&str; 2]] = &[
    [
        "Write the release notes for version 2.4",
        "Écris les notes de version de la 2.4",
    ],
    [
        "What's the weather in Paris tomorrow?",
        "Quel temps fait-il à Paris demain ?",
    ],
    [
        "When you're done, run the full test suite",
        "Quand tu as fini, lance tous les tests",
    ],
    [
        "After that, open a pull request",
        "Après ça, ouvre une pull request",
    ],
    [
        "Next, fix the login bug",
        "Ensuite, corrige le bug de connexion",
    ],
    [
        "Summarize yesterday's meeting notes",
        "Résume les notes de la réunion d'hier",
    ],
    [
        "Can you check why the CI is red on main?",
        "Tu peux regarder pourquoi la CI est rouge sur main ?",
    ],
    [
        "Remind me to call the bank",
        "Rappelle-moi d'appeler la banque",
    ],
    [
        "New task: rename the project to Atlas",
        "Nouvelle tâche : renomme le projet en Atlas",
    ],
    [
        "What does the cache module do?",
        "À quoi sert le module de cache ?",
    ],
    [
        "Let's look at the payment page next",
        "On regarde la page de paiement après",
    ],
    [
        "Draft an email to the design team",
        "Rédige un e-mail pour l'équipe design",
    ],
    [
        "And then deploy it to staging",
        "Et ensuite déploie sur staging",
    ],
    [
        "Also, unrelated: what time is it in Tokyo?",
        "Aussi, rien à voir : quelle heure est-il à Tokyo ?",
    ],
    [
        "Another thing: the logo is blurry on Android",
        "Autre chose : le logo est flou sur Android",
    ],
    [
        "Create a new branch for the search feature",
        "Crée une nouvelle branche pour la recherche",
    ],
    [
        "How many users signed up this week?",
        "Combien d'inscrits cette semaine ?",
    ],
    [
        "No hurry, but clean up the old logs",
        "Rien d'urgent, mais nettoie les vieux logs",
    ],
    [
        "Later, update the dependencies",
        "Plus tard, mets à jour les dépendances",
    ],
    [
        "Also look at the crash report from this morning",
        "Regarde aussi le rapport de crash de ce matin",
    ],
];
