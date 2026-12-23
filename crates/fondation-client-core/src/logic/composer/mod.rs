//! COMPOSER: what sending a message does, the queue behind a running turn, and the side chat.

pub mod desk;
pub mod follow_up;
pub mod phone;
pub mod queue;
pub mod send;
pub mod side_chat;
pub mod triggers;

use serde::{Deserialize, Serialize};

/// A file already on the machine, joined to a message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct TurnAttachment {
    pub hash_blake3: String,
    pub filename: String,
    pub mime: String,
    pub size_bytes: u64,
}

/// First 8 hexadecimal digits of a UUID, as the Swift apps build their ids.
fn short_id(prefix: &str) -> String {
    let id = uuid::Uuid::new_v4().simple().to_string();
    format!("{prefix}_{}", &id[..8])
}

pub fn new_run_id() -> String {
    short_id("run")
}

pub fn new_thread_id() -> String {
    short_id("thr")
}

pub fn new_key() -> String {
    format!("k_{}", uuid::Uuid::new_v4().to_string().to_uppercase())
}

/// Path of a composer menu entry, as `GET /api/projects/{id}/paths` gives it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ProjectPathEntry {
    /// Also its id in the list.
    pub path: String,
    /// `file` or `directory`.
    pub kind: String,
}

/// Skill or command of the composer menus.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ComposerCatalogEntry {
    pub name: String,
    pub description: String,
    /// `personal` or `project`.
    pub scope: String,
    /// File of the instructions.
    pub path: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ComposerCatalog {
    pub skills: Vec<ComposerCatalogEntry>,
    pub commands: Vec<ComposerCatalogEntry>,
}

/// What a menu of the composer lists.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ComposerMenu {
    ProjectPaths,
    Skills,
    Commands,
}

/// The menu a character opens: `@` files and folders, `$` skills, `/` commands.
#[uniffi::export]
pub fn composer_menu(trigger: String) -> Option<ComposerMenu> {
    match trigger.as_str() {
        "@" => Some(ComposerMenu::ProjectPaths),
        "$" => Some(ComposerMenu::Skills),
        "/" => Some(ComposerMenu::Commands),
        _ => None,
    }
}

/// Entries of the `@` menu; empty when unreadable.
#[uniffi::export]
pub fn project_path_entries(body: String) -> Vec<ProjectPathEntry> {
    serde_json::from_str(&body).unwrap_or_default()
}

/// Skills and commands of `GET /api/composer/catalog`; empty when unreadable.
#[uniffi::export]
pub fn composer_catalog(body: String) -> ComposerCatalog {
    serde_json::from_str(&body).unwrap_or_default()
}

#[uniffi::export]
pub fn composer_catalog_entry_id(entry: ComposerCatalogEntry) -> String {
    format!("{}:{}:{}", entry.scope, entry.name, entry.path)
}

/// The next message the machine suggests.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PromptSuggestion {
    pub run_id: String,
    pub text: String,
}

/// The answer may be `null`: no suggestion.
#[uniffi::export]
pub fn prompt_suggestion(body: String) -> Option<PromptSuggestion> {
    serde_json::from_str(&body).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from `FondationAPI+Composer.swift` and `FondationAPI+Requests.swift`.
    #[test]
    fn menus_and_suggestions_decode() {
        let p = project_path_entries(r#"[{"path":"src","kind":"directory"}]"#.into());
        assert_eq!(
            (p[0].path.as_str(), p[0].kind.as_str()),
            ("src", "directory")
        );
        assert!(project_path_entries("x".into()).is_empty());
        let c = composer_catalog(
            r#"{"skills":[{"name":"n","description":"d","scope":"project","path":"/p"}],"commands":[]}"#.into(),
        );
        assert_eq!(
            composer_catalog_entry_id(c.skills[0].clone()),
            "project:n:/p"
        );
        assert_eq!(composer_menu("$".into()), Some(ComposerMenu::Skills));
        assert_eq!(composer_menu("a".into()), None);
        assert_eq!(prompt_suggestion("null".into()), None);
        assert_eq!(
            prompt_suggestion(r#"{"run_id":"r","text":"t"}"#.into())
                .unwrap()
                .text,
            "t"
        );
    }

    #[test]
    fn ids_have_the_shape_of_the_swift_apps() {
        let run = new_run_id();
        assert_eq!(run.len(), 12);
        assert!(
            run[4..]
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        );
        assert_eq!(new_key().len(), 38);
    }
}
