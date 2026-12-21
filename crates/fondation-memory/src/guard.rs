//! Guards before any automatic or agent write: no secrets, no health data (owner decision 6).
//!
//! The daemon masks known secrets first (`memory_backup::redact`); what still looks like a
//! credential here is refused rather than stored.

use std::sync::OnceLock;

use regex::Regex;

fn secret_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(concat!(
            r"(?i)(-----BEGIN [A-Z ]*PRIVATE KEY-----",
            r"|\bsk-[a-z0-9_-]{16,}",
            r"|\bgh[pousr]_[a-z0-9]{20,}",
            r"|\bgithub_pat_[a-z0-9_]{20,}",
            r"|\bxox[abprs]-[a-z0-9-]{10,}",
            r"|\bAKIA[0-9A-Z]{16}\b",
            r"|\beyJ[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}",
            r"|\b(password|passwd|mot de passe|api[_ -]?key|secret|token)\s*[:=]\s*\S{6,})",
        ))
        .expect("secret regex")
    })
}

fn health_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(concat!(
            r"(?i)\b(health ?kit|apple health|sant[ée]|health data|heart ?rate|fr[ée]quence cardiaque",
            r"|hrv|vo2 ?max|blood|sang|glyc[ée]mie|glucose|cholest[ée]rol|tension art[ée]rielle",
            r"|blood pressure|sleep (score|data|stage)|sommeil|body weight|(my|his|her) weight|(mon|son|ton) poids|bmi|imc|calories",
            r"|m[ée]dica(ment|tion)|medication|prescription|ordonnance",
            r"|maladie|disease|illness|allerg\w*|pregnan\w*|enceinte|th[ée]rap\w*|psychiatr\w*",
            r"|depress\w*|anxi[ée]t\w*|mental health|sant[ée] mentale|menstrua\w*",
            r"|cycle menstruel|workout|entra[îi]nement sportif|steps count|nombre de pas)\b",
        ))
        .expect("health regex")
    })
}

/// The text still carries something that looks like a credential.
pub fn looks_secret(text: &str) -> bool {
    secret_re().is_match(text)
}

/// The text is about the user's health (owner decision 6: no health memories for now).
pub fn looks_health(text: &str) -> bool {
    health_re().is_match(text)
}

/// Why an automatic or agent write is refused, or `None` when it may be stored.
pub fn refusal(text: &str) -> Option<&'static str> {
    if looks_secret(text) {
        return Some("This looks like a secret. Memories never hold credentials.");
    }
    if looks_health(text) {
        return Some("Health information is not kept in memory.");
    }
    None
}
