//! Guards of the store: no secrets, whoever writes ([`crate::store`] checks every way in), and
//! no health data from agents, extraction and import (owner decision 6).
//!
//! The daemon masks known secrets first (`memory_backup::redact`); what still looks like a
//! credential here is refused rather than stored. A reason never holds the value.

use std::sync::OnceLock;

use regex::Regex;

use crate::{credentials, health};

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
            r"|\bASIA[0-9A-Z]{16}\b|\bAIza[0-9A-Za-z_-]{35}",
            r"|\bglpat-[a-z0-9_-]{20,}|\bnpm_[a-z0-9]{36}\b|\bhf_[a-z0-9]{30,}|\bxai-[a-z0-9]{20,}",
            r"|\b[srp]k_(?:live|test)_[a-z0-9]{10,}",
            r"|\bbearer\s+[a-z0-9._~+/=-]{16,}",
            r"|[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@",
            r"|\beyJ[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}",
            r"|\b(password|passwd|mot de passe|api[_ -]?key|secret|token)\s*[:=]\s*\S{6,})",
        ))
        .expect("secret regex")
    })
}

/// Why a text with a secret is not stored, whoever wrote it.
pub const SECRET_REFUSED: &str = "This looks like a password or a key, so it was not saved.";

/// The text carries something that looks like a credential.
pub fn looks_secret(text: &str) -> bool {
    secret_re().is_match(text) || credentials::in_text(text)
}

/// The subject or the text carries something that looks like a credential.
pub fn secret_in(subject: &str, text: &str) -> bool {
    looks_secret(text) || looks_secret(subject) || credentials::under_subject(subject, text)
}

/// The text is about the user's health (owner decision 6: no health memories for now).
pub fn looks_health(text: &str) -> bool {
    health::in_text(text)
}

/// Why an automatic or agent write is refused, or `None` when it may be stored.
pub fn refusal(subject: &str, text: &str) -> Option<&'static str> {
    if secret_in(subject, text) {
        return Some(SECRET_REFUSED);
    }
    if looks_health(&format!("{subject}: {text}")) {
        return Some("Health information is not kept in memory.");
    }
    None
}
