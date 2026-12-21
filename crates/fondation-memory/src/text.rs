//! Text helpers: subject normalization, the FTS5 query of a free text, token estimates.

/// Lowercase, accents kept, punctuation and repeated spaces dropped: "Test command!" and
/// "test  command" are the same subject.
pub fn normalize_subject(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut space = false;
    for c in s.trim().chars() {
        if c.is_alphanumeric() {
            out.extend(c.to_lowercase());
            space = false;
        } else if !out.is_empty() && !space {
            out.push(' ');
            space = true;
        }
    }
    out.trim_end().chars().take(120).collect()
}

/// Same text for dedup: case, spaces and the final period ignored.
pub fn normalize_text(s: &str) -> String {
    s.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .trim_end_matches(['.', '!'])
        .to_lowercase()
}

/// Trims and caps a memory text at [`crate::MAX_TEXT_CHARS`].
pub fn clean_text(s: &str) -> String {
    let t = s.trim();
    if t.chars().count() <= crate::MAX_TEXT_CHARS {
        return t.to_string();
    }
    let mut out: String = t.chars().take(crate::MAX_TEXT_CHARS - 1).collect();
    out.push('…');
    out
}

/// Common words that only add noise to a keyword query (English and French).
const STOP: &[&str] = &[
    "the", "and", "for", "with", "that", "this", "what", "which", "how", "are", "was", "you",
    "your", "can", "does", "did", "have", "has", "from", "into", "about", "les", "des", "une",
    "est", "que", "qui", "quoi", "pour", "avec", "dans", "sur", "pas", "par", "mon", "mes", "ton",
    "tes", "son", "ses", "nous", "vous", "elle", "ils", "quel", "quelle", "comment", "faire",
    "fait", "être", "avoir", "the", "please", "stp", "merci",
];

/// FTS5 query of a free text: its words of three letters or more, quoted, joined by OR.
/// `None` when nothing is left.
pub fn fts_query(text: &str) -> Option<String> {
    let mut words: Vec<String> = Vec::new();
    for w in text.split(|c: char| !c.is_alphanumeric()) {
        let w = w.to_lowercase();
        if w.chars().count() < 3 || STOP.contains(&w.as_str()) || words.contains(&w) {
            continue;
        }
        words.push(w);
        if words.len() >= 24 {
            break;
        }
    }
    if words.is_empty() {
        return None;
    }
    Some(
        words
            .iter()
            .map(|w| format!("\"{w}\""))
            .collect::<Vec<_>>()
            .join(" OR "),
    )
}

/// Rough token count of a text (4 characters a token), enough for a budget.
pub fn estimate_tokens(s: &str) -> usize {
    s.chars().count().div_ceil(4)
}
