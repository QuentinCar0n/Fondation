//! What is about the person's health, and what only names it in a software project (#15).

use crate::guard::{looks_health, refusal};

const HEALTH: &[&str] = &[
    "I take insulin every morning.",
    "The user takes insulin and has asthma.",
    "The user has epilepsy.",
    "Diagnosed with type 2 diabetes in 2019.",
    "She is allergic to peanuts.",
    "Has migraines twice a week.",
    "Takes ibuprofen for back pain.",
    "The user had surgery in May.",
    "Heart rate at rest is 52.",
    "Weighs 82 kg and wants to lose weight.",
    "Sleeps six hours a night.",
    "The user logs their insulin in an app.",
    "My blood pressure is high, the app shows it on the first screen.",
    "Runs a workout every Tuesday.",
    "J'ai de l'asthme.",
    "Je prends de l'insuline tous les matins.",
    "L'utilisateur est diabétique.",
    "Il souffre d'épilepsie.",
    "Elle est enceinte de six mois.",
    "Traitement contre l'hypertension.",
    "Dort cinq heures par nuit.",
    "Intolérant au gluten.",
];

const PROJECT: &[&str] = &[
    "Run the workout tests with xcodebuild.",
    "HealthKit background delivery needs the entitlement.",
    "The app reads Apple Health and shows sleep data on the first screen.",
    "The heart rate chart is drawn in Swift.",
    "Projet principal : app de santé avec Apple Health.",
    "The onboarding screen asks about allergies and medication.",
    "The API returns glucose in mg/dL.",
    "Les entraînements sportifs sont lus par le module Swift.",
    "The poller sleeps 2 hours between runs.",
    "La mise en sommeil du Mac coupe le serveur.",
    "Run flutter doctor before a release.",
    "The depressed state of a button uses the darker color.",
    "Set font weight to 600 for titles.",
    "The health check of the server is /healthz.",
    "The build runs once a night.",
    "Use a stroke width of 2.",
];

#[test]
fn a_health_fact_is_seen_in_english_and_french() {
    let kept: Vec<_> = HEALTH.iter().filter(|s| !looks_health(s)).collect();
    assert!(kept.is_empty(), "kept as memories: {kept:#?}");
}

#[test]
fn a_project_that_works_on_health_can_be_remembered() {
    let lost: Vec<_> = PROJECT.iter().filter(|s| looks_health(s)).collect();
    assert!(lost.is_empty(), "refused by mistake: {lost:#?}");
}

#[test]
fn the_subject_says_it_too() {
    assert!(refusal("medication", "Every morning, ten units.").is_some());
    assert!(refusal("asthme", "Depuis 2010.").is_some());
    assert!(refusal("test command", "Every morning, ten runs.").is_none());
}
