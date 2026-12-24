//! "Add provider" (`AddProviderSheet.swift`).

use crate::logic::settings::providers::ProviderConfig;
use crate::logic::swift;

fn letters(s: &str) -> bool {
    let ok = |c: char| swift::is_letter(c) || swift::is_number(c) || c == '-' || c == '_';
    !s.is_empty() && s.chars().all(ok)
}

/// Whether an instance may have this id: letters, digits, `-`, `_`, and not taken.
#[uniffi::export]
pub fn provider_id_free(id: &str, taken: Vec<String>) -> bool {
    letters(id) && !taken.iter().any(|t| t == id)
}

/// `codex_work`, then `codex_work2`.
#[uniffi::export]
pub fn provider_id_offered(driver: &str, taken: Vec<String>) -> String {
    let first = format!("{driver}_work");
    let next = (2..).map(|n| format!("{first}{n}"));
    let mut all = std::iter::once(first.clone()).chain(next);
    all.find(|id| !taken.contains(id)).unwrap_or(first)
}

/// The agents of the registry a search finds, by name or driver.
#[uniffi::export]
pub fn provider_registry_search(
    registry: Vec<ProviderConfig>,
    query: String,
) -> Vec<ProviderConfig> {
    let q = query.to_lowercase();
    let found =
        |c: &ProviderConfig| c.label.to_lowercase().contains(&q) || c.driver_kind.contains(&q);
    registry.into_iter().filter(found).collect()
}

/// The words of a command. Quotes keep a path with spaces in one: the Mac cuts at each space,
/// which no path of `C:\Program Files` survives.
fn words(command: &str) -> Vec<String> {
    let mut words = Vec::new();
    let (mut word, mut quote, mut open) = (String::new(), None, false);
    for c in command.chars() {
        match quote {
            Some(q) if c == q => quote = None,
            Some(_) => word.push(c),
            None if c == '"' || c == '\'' => (quote, open) = (Some(c), true),
            None if c.is_whitespace() => {
                if open || !word.is_empty() {
                    words.push(std::mem::take(&mut word));
                }
                open = false;
            }
            None => word.push(c),
        }
    }
    if open || !word.is_empty() {
        words.push(word);
    }
    words
}

/// "Local ACP command": an agent that is on the machine. None: no executable.
#[uniffi::export]
pub fn provider_from_command(command: &str) -> Option<ProviderConfig> {
    let mut words = words(command).into_iter();
    let program = words.next().filter(|p| !p.is_empty())?;
    Some(ProviderConfig {
        instance_id: "acp-custom".into(),
        label: program.clone(),
        driver_kind: "acp".into(),
        binary_path: Some(program),
        args: words.collect(),
        default_model: None,
        enabled: true,
        accent_color: None,
        badge_label: None,
        font_design: None,
        font_weight: None,
    })
}
