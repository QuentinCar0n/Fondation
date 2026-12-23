//! What the command palette of the phone and tablet keeps for a query
//! (`MobileCommandPalette.results`). The desktop palette has other rules: `shell::palette_matches`.

/// One command, project or thread, in the order the palette lists them.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PaletteEntry {
    pub id: String,
    pub title: String,
    pub detail: Option<String>,
    pub terms: Vec<String>,
    /// A command, not a project or a thread.
    pub command: bool,
}

/// Ids of the entries that match, in the given order. A leading `>` keeps the commands only.
#[uniffi::export]
pub fn command_palette_matches(query: String, entries: Vec<PaletteEntry>) -> Vec<String> {
    let q = query.trim().to_lowercase();
    let (commands_only, needle) = match q.strip_prefix('>') {
        Some(rest) => (true, rest.trim()),
        None => (false, q.as_str()),
    };
    let has = |s: &String| s.to_lowercase().contains(needle);
    entries
        .into_iter()
        .filter(|e| e.command || !commands_only)
        .filter(|e| has(&e.title) || e.terms.iter().any(has) || e.detail.as_ref().is_some_and(has))
        .map(|e| e.id)
        .collect()
}

/// Whether a query also searches the text of the messages: from two characters, commands apart.
#[uniffi::export]
pub fn command_palette_searches_messages(query: String) -> bool {
    let q = query.trim();
    q.chars().count() >= 2 && !q.starts_with('>')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(id: &str, title: &str, terms: &[&str], command: bool) -> PaletteEntry {
        PaletteEntry {
            id: id.into(),
            title: title.into(),
            detail: (!command).then(|| "Demo · Studio".into()),
            terms: terms.iter().map(|t| t.to_string()).collect(),
            command,
        }
    }

    #[test]
    fn titles_terms_and_details_match() {
        let all = || {
            vec![
                entry("usage", "Usage", &["limits", "quota"], true),
                entry("p", "Limits lab", &[], false),
                entry("t", "Fix the build", &[], false),
            ]
        };
        let ids = |q: &str| command_palette_matches(q.into(), all());
        assert_eq!(ids(""), ["usage", "p", "t"]);
        assert_eq!(ids(" LIMITS "), ["usage", "p"]);
        assert_eq!(ids("> limits"), ["usage"]);
        assert_eq!(ids(">"), ["usage"]);
        assert_eq!(ids("studio"), ["p", "t"]);
        assert!(ids("nothing").is_empty());
    }

    #[test]
    fn messages_are_searched_from_two_characters() {
        assert!(command_palette_searches_messages(" ab ".into()));
        assert!(!command_palette_searches_messages("a".into()));
        assert!(!command_palette_searches_messages(">ab".into()));
    }
}
