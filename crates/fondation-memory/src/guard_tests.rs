//! What memory refuses, and the ordinary sentences it must keep (#15). Every value is made up.

use crate::guard::{looks_secret, refusal, secret_in};
use crate::*;

const SECRETS: &[&str] = &[
    // English sentences.
    "The staging password is Sunflower!2026.",
    "The staging password is now Sunflower2026",
    "The password for the demo account is hunter22.",
    "The password we use for the demo server is still Sunflower!2026",
    "The wifi password is sunflower.",
    "The password is Sunflower.",
    "The admin password is \"blue kettle\".",
    "The passphrase was changed to Kettle-Blue-42",
    "Log in with password Sunflower2026 on staging.",
    "Use Sunflower!2026 as the password of the test account.",
    "Sunflower!2026 is the staging password.",
    "The PIN is 4821.",
    "The API key for the weather service is a81bc81b0dead4e5.",
    "The deploy token is x9f3k2m8q1z7w5v0.",
    "DB_PASSWORD is Sunflower!2026 on staging",
    "The staging password:\nSunflower!2026",
    // French sentences.
    "Le mot de passe de staging est Soleil!2026.",
    "Le mot de passe du compte de test est soleil2026",
    "Mot de passe wifi : soleil2026",
    "Le mdp admin est Soleil2026",
    "La clé d'API de la météo est a81bc81b0dead4e5",
    "Le code PIN est 4821",
    // Name and password pairs.
    "Test account: demo@example.com / Sunflower!2026",
    "Test account: demo@example.com / sunflower2026",
    "Sign in as demo@example.com with Sunflower!2026",
    "demo@example.com:Sunflower!2026",
    "Login: admin / admin1234",
    "Compte de test : demo / Soleil!2026",
    // Known shapes.
    "The staging database is postgres://app:Sunflower@db.example.com/app",
    "password: Sunflower2026",
    "The key is AIzaSyA1234567890abcdefghijklmnopqrstuv",
    "Stripe uses sk_live_51Habcdefghijklmnop",
];

const ORDINARY: &[&str] = &[
    "The login page asks for a password.",
    "The password is required.",
    "The password is hashed with argon2id.",
    "Passwords are hashed with SHA-256 and a salt of 16 bytes.",
    "The password must have at least 12 characters, 1 digit and 1 symbol.",
    "The password is stored in 1Password.",
    "The staging password is in the OnePass item 'Staging'.",
    "The password is read from DB_PASSWORD.",
    "The password is empty in the test database.",
    "The password for staging is wrong.",
    "The password reset lives in src/auth/reset_v2.rs.",
    "The password manager is OnePass2.",
    "Never write a password in a commit message.",
    "Password rules changed on 2026-12-23 in PR #1042.",
    "The API key is in the environment variable OPENAI_API_KEY.",
    "The API key is read from ~/.config/app2/key.json.",
    "Tokens expire after 3600 seconds.",
    "The token is valid for 24h.",
    "The token limit is 128000 for gpt-4o-2024.",
    "The injection budget is 1500 tokens.",
    "The access token is a JWT signed with RS256.",
    "The design tokens are in FondationTokens2.swift.",
    "Secret scanning uses gitleaks v8.18.0 in actions/checkout@v4.",
    "The secret is called prod-db.",
    "The token parser was fixed in commit 3f2a9c1d8e7b6a5f4c3b2a1908f7e6d5c4b3a291.",
    "Secret requests of thread 47c221bc-1e08-41f8-87a1-5752e18d5862 are in the log.",
    "The credentials are OAuth2 client credentials.",
    "The test account is demo@example.com.",
    "Login: OAuth2 / SAML2",
    "Write to demo@example.com with iOS bugs.",
    "The password was rotated on Friday.",
    "The password is shared with the team through OnePass.",
    "The PIN is asked at each start.",
    "The password check is in guard.rs:88-93 for every user.",
    "The user picked #4353D6 / #8EA5FD as accent.",
    "The secret broker answers in 200ms on opus-4-5.",
    "Le mot de passe est obligatoire.",
    "Le mot de passe est demandé à chaque connexion.",
    "La page de connexion demande un mot de passe de 12 caractères.",
    "Le jeton expire au bout de 30 minutes.",
    "Le mot de passe est dans OnePass.",
    "Staging deploys on Friday.",
    "Run the tests with cargo nextest run --profile ci2.",
    "The staging port is 4100.",
];

#[test]
fn a_secret_in_a_plain_sentence_is_seen() {
    let kept: Vec<_> = SECRETS.iter().filter(|s| !looks_secret(s)).collect();
    assert!(kept.is_empty(), "kept as memories: {kept:#?}");
}

#[test]
fn an_ordinary_sentence_about_passwords_passes() {
    let lost: Vec<_> = ORDINARY.iter().filter(|s| looks_secret(s)).collect();
    assert!(lost.is_empty(), "refused by mistake: {lost:#?}");
}

#[test]
fn the_subject_is_read_too() {
    assert!(secret_in("password Sunflower!2026", "Use it for staging."));
    assert!(secret_in("staging password", "Sunflower!2026"));
    assert!(secret_in("mot de passe", "soleil2026"));
    assert!(secret_in("test account", "demo / Sunflower2026"));
    assert!(!secret_in("staging password", "In OnePass."));
    assert!(!secret_in("password reset", "Links expire after an hour."));
    assert!(!secret_in("test command", "test-b2"));
}

#[test]
fn the_reason_never_holds_the_value() {
    let why = refusal("", "The staging password is Sunflower!2026.").unwrap();
    assert!(!why.contains("Sunflower"), "{why}");
}

const SECRET: &str = "The staging password is Sunflower!2026.";

fn new(source: &str, text: &str) -> NewMemory {
    NewMemory::new("user", Kind::Semantic, text).source(source)
}

fn refused<T: std::fmt::Debug>(r: Result<T>) {
    match r {
        Err(MemoryError::Invalid(why)) => assert!(!why.contains("Sunflower"), "{why}"),
        other => panic!("not refused: {other:?}"),
    }
}

/// A memory written before the check existed.
fn stored_before(s: &MemoryStore, id: &str, status: &str) {
    s.add(new("thr_a", &format!("Old fact {id}.")), 1).unwrap();
    s.conn
        .lock()
        .execute(
            "UPDATE memories SET id = ?1, text = ?2, status = ?3 WHERE text = ?4",
            rusqlite::params![
                id,
                format!("{SECRET} {id}"),
                status,
                format!("Old fact {id}.")
            ],
        )
        .unwrap();
}

#[test]
fn the_store_refuses_a_secret_from_every_writer() {
    let s = MemoryStore::open_in_memory().unwrap();
    for source in ["user", "thr_a", "import:claude-md"] {
        refused(s.add(new(source, SECRET), 1));
        refused(s.add(new(source, "Use it.").subject("password Sunflower!2026"), 1));
    }
    let m = s.add(new("user", "Staging is slow."), 1).unwrap().memory;
    for patch in [
        MemoryPatch {
            text: Some(SECRET.into()),
            ..Default::default()
        },
        MemoryPatch {
            subject: Some("password Sunflower!2026".into()),
            ..Default::default()
        },
    ] {
        refused(s.update(&m.id, &patch, 2));
    }
    assert_eq!(s.get(&m.id).unwrap(), m, "a refused edit changes nothing");
    stored_before(&s, "mem_old", "pending");
    refused(s.approve("mem_old", 3));
    assert_eq!(s.get("mem_old").unwrap().status, Status::Pending);
}

#[test]
fn a_backup_does_not_bring_a_secret_back() {
    let a = MemoryStore::open_in_memory().unwrap();
    a.add(new("user", "Staging is slow."), 1).unwrap();
    stored_before(&a, "mem_old", "active");
    let b = MemoryStore::open_in_memory().unwrap();
    assert_eq!(b.restore(&a.export_all().unwrap()).unwrap(), 1);
    assert!(b.get("mem_old").is_err());
}

#[test]
fn a_secret_already_stored_waits_apart_and_is_not_deleted() {
    let s = MemoryStore::open_in_memory().unwrap();
    s.add(new("user", "Staging is slow."), 1).unwrap();
    stored_before(&s, "mem_old", "active");
    s.update(
        "mem_old",
        &MemoryPatch {
            pinned: Some(true),
            ..Default::default()
        },
        2,
    )
    .unwrap();
    assert_eq!(s.set_secrets_aside(5).unwrap(), 1);
    assert_eq!(s.set_secrets_aside(6).unwrap(), 0);
    assert_eq!(s.get("mem_old").unwrap().status, Status::Pending);
    assert!(s.pinned(&["user".into()]).unwrap().is_empty());
    assert_eq!(s.counts().unwrap(), (1, 1));
    // Reworded by the person, it can be used again.
    s.update(
        "mem_old",
        &MemoryPatch {
            text: Some("The staging password is in OnePass.".into()),
            ..Default::default()
        },
        7,
    )
    .unwrap();
    s.approve("mem_old", 8).unwrap();
    assert_eq!(s.counts().unwrap(), (2, 0));
}
