//! The commands of a widget: who saved each one, and which may run.
//!
//! A widget runs only the commands of its record (`Widget::commands`). The person's own save in
//! the app records its commands. An agent's save records those that have a yes: from the card
//! that `widget_save` or `widget_preview` opens in its chat, or from Full access. A command and
//! its folder are compared byte for byte; the time limit is not part of the question.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::spec::Widget;
use crate::daemon_cards::Card;

/// `by` of a command that the person saved in the app.
pub const PERSON: &str = "person";
/// `by` of a command that an agent saved, with a yes or in Full access.
pub const AGENT: &str = "agent";
/// `by` of a command saved before this record: it runs, and an agent's change asks.
pub const EARLIER: &str = "earlier";

/// One command that a widget may run. `by` is text, so a daemon reads the words of a newer one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedCommand {
    #[serde(default)]
    pub command: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default)]
    pub by: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    #[serde(default)]
    pub at_ms: i64,
}

/// A command and its folder, as written.
pub type Key = (String, Option<String>);

/// Where a widget uses a command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Use {
    pub key: Key,
    /// The button's action, or `None` for a source.
    pub button: Option<String>,
}

/// Every command of the sources, then of the buttons.
pub fn uses(w: &Widget) -> Vec<Use> {
    let of = |v: &Value| -> Option<Key> {
        if v.get("kind").and_then(Value::as_str) != Some("command") {
            return None;
        }
        let text = |k: &str| v.get(k).and_then(Value::as_str).map(String::from);
        Some((text("command").unwrap_or_default(), text("cwd")))
    };
    let sources = w.sources.values().filter_map(|v| {
        Some(Use {
            key: of(v)?,
            button: None,
        })
    });
    let buttons = w.actions.iter().filter_map(|(name, v)| {
        Some(Use {
            key: of(v)?,
            button: Some(name.clone()),
        })
    });
    sources.chain(buttons).collect()
}

fn saved<'a>(w: &'a Widget, (command, cwd): &Key) -> Option<&'a SavedCommand> {
    let list = w.commands.as_deref().unwrap_or_default();
    list.iter().find(|c| c.command == *command && c.cwd == *cwd)
}

/// The uses in `w` that need a yes: `old` is the saved widget it replaces, `yes` the commands
/// that already have one in this chat.
pub fn unanswered(w: &Widget, old: Option<&Widget>, yes: impl Fn(&Key) -> bool) -> Vec<Use> {
    uses(w)
        .into_iter()
        .filter(|u| {
            let known = old.and_then(|o| saved(o, &u.key));
            known.is_none_or(|c| c.by == EARLIER) && !yes(&u.key)
        })
        .collect()
}

/// The record of `w` after a save: a known command keeps its line, a new one gets `by`.
pub fn record(w: &mut Widget, old: Option<&Widget>, by: &str, thread_id: Option<&str>, now: i64) {
    let mut list: Vec<SavedCommand> = Vec::new();
    for u in uses(w) {
        if list
            .iter()
            .any(|c| c.command == u.key.0 && c.cwd == u.key.1)
        {
            continue;
        }
        let known = old.and_then(|o| saved(o, &u.key));
        // An agent's save of an earlier command has its yes by now.
        let kept = known.filter(|c| c.by != EARLIER || by == PERSON).cloned();
        list.push(kept.unwrap_or_else(|| SavedCommand {
            command: u.key.0,
            cwd: u.key.1,
            by: by.into(),
            thread_id: thread_id.map(String::from),
            at_ms: now,
        }));
    }
    w.commands = Some(list);
}

/// A widget read from a file without this record: its commands keep running.
pub fn adopt(w: &mut Widget) {
    if w.commands.is_none() {
        let at = w.updated_at_ms;
        record(w, None, EARLIER, None, at);
    }
}

/// Why `w` does not run this command now.
pub fn refusal(w: &Widget, command: &str, cwd: Option<&str>) -> Option<String> {
    let key = (command.to_string(), cwd.map(String::from));
    let Some(line) = saved(w, &key) else {
        return Some("this command has no yes from the user: save the widget again".into());
    };
    if line.by == EARLIER {
        return None;
    }
    folder_problem(cwd)
}

/// A command never runs in another folder than the one written.
fn folder_problem(cwd: Option<&str>) -> Option<String> {
    let cwd = cwd?;
    let whole = cwd.starts_with('/') || cwd == "~" || cwd.starts_with("~/");
    if !whole {
        return Some(format!(
            "cwd \"{cwd}\": give a whole path, from / or from ~/"
        ));
    }
    let dir = super::resolve::expand_home(cwd);
    (!std::path::Path::new(&dir).is_dir()).then(|| format!("the folder {cwd} does not exist"))
}

/// The problems of the folders in `list`.
pub fn folder_problems(list: &[Use]) -> Vec<String> {
    let mut out: Vec<String> = list
        .iter()
        .filter_map(|u| folder_problem(u.key.1.as_deref()))
        .collect();
    out.dedup();
    out
}

/// One card for the whole widget.
pub fn card(w: &Widget, list: &[Use]) -> Card {
    let name: String = w
        .name
        .split(|c: char| c.is_whitespace() || c.is_control())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(60)
        .collect();
    // The apps fold a long card to its first lines: how many commands there are comes first,
    // and a command comes before its folder.
    let head = match list.len() {
        0 | 1 => format!("Widget: {name}"),
        n => format!("Widget: {name} · {n} commands"),
    };
    let blocks: Vec<String> = list
        .iter()
        .map(|u| {
            let when = match &u.button {
                Some(action) => format!("Button \"{action}\""),
                None => "Each refresh".into(),
            };
            let folder = u.key.1.as_deref().unwrap_or("your home folder");
            format!("{when}:\n{}\nFolder: {folder}", u.key.0)
        })
        .collect();
    let title = if list.len() == 1 {
        "Let a widget run this command from now on"
    } else {
        "Let a widget run these commands from now on"
    };
    Card {
        prefix: fondation_protocol::WIDGET_APPROVAL_PREFIX,
        title: title.into(),
        detail: format!("{head}\n{}", blocks.join("\n\n")),
        source: "Widgets",
    }
}
