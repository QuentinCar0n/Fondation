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

/// Link words that do not change what a subject names (English and French).
const LINK_WORDS: &[&str] = &[
    "a", "an", "the", "of", "for", "to", "in", "on", "le", "la", "les", "l", "un", "une", "de",
    "du", "des", "d", "pour",
];

/// What two subjects must share to be the same one: their words without link words, final `s`
/// and order. "Test command", "the tests command" and "command for tests" are one subject;
/// "staging port" and "production port" are two.
pub fn subject_key(s: &str) -> String {
    let subject = normalize_subject(s);
    let mut words: Vec<&str> = subject
        .split(' ')
        .filter(|w| !w.is_empty() && !LINK_WORDS.contains(w))
        .map(|w| match w.strip_suffix('s') {
            Some(one) if one.chars().count() >= 3 && !one.ends_with('s') => one,
            _ => w,
        })
        .collect();
    if words.is_empty() {
        return subject;
    }
    words.sort_unstable();
    words.dedup();
    words.join(" ")
}

/// Two texts that share most of their words, a hint that one may correct the other. Only ever a
/// question to the writer, never a reason to drop or close a memory.
pub fn share_most_words(a: &str, b: &str) -> bool {
    let (a, b) = (words(a), words(b));
    let shared = a.intersection(&b).count();
    shared >= 2 && 10 * shared >= 3 * (a.len() + b.len())
}

/// How many words of three letters or more two texts share, common words left out.
pub fn shared_words(a: &str, b: &str) -> usize {
    words(a)
        .intersection(&words(b))
        .filter(|w| w.chars().count() >= 3 && !STOP.contains(&w.as_str()))
        .count()
}

fn words(s: &str) -> std::collections::HashSet<String> {
    let clean: String = s
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { ' ' })
        .collect();
    clean
        .to_lowercase()
        .split_whitespace()
        .filter(|w| !matches!(*w, "the" | "le" | "la" | "les" | "with"))
        .map(str::to_string)
        .collect()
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

/// FTS5 query of what a person types in a search field: every word, by its start, short ones too.
/// `None` when there is no word.
pub fn search_query(text: &str) -> Option<String> {
    let words: Vec<String> = text
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .take(24)
        .map(|w| format!("\"{}\"*", w.to_lowercase()))
        .collect();
    (!words.is_empty()).then(|| words.join(" AND "))
}

/// Rough token count of a text (4 characters a token), enough for a budget.
pub fn estimate_tokens(s: &str) -> usize {
    s.chars().count().div_ceil(4)
}
