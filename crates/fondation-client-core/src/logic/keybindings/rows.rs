//! The rows of Settings > Keybindings.

use std::cmp::Ordering;
use std::collections::{BTreeSet, HashMap};

use super::catalog::{GROUPS, LINES, UNBOUND, base, group_of, line};
use super::saved::{Keybinding, KeybindingScript, keybinding_caps, keybinding_label, normalize};
use super::when::{names, normal};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KeybindingRow {
    pub binding: Keybinding,
    pub title: String,
    pub caps: Vec<String>,
    /// Not exactly a line of the defaults.
    pub custom: bool,
    /// "Reset to default" can be offered: the line of a command that has a default.
    pub has_default: bool,
    /// "Conflicts with ...", or empty.
    pub conflict: String,
    /// "Unknown condition: ...", or empty.
    pub unknown: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KeybindingGroup {
    pub id: String,
    pub title: String,
    pub rows: Vec<KeybindingRow>,
}

/// An entry of "Add keybinding".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KeybindingChoice {
    pub command: String,
    pub title: String,
    /// Its default keys, or empty.
    pub keys: String,
    pub when: String,
    /// A script of a project: these come after a divider.
    pub is_script: bool,
}

/// Variables the clause editor offers first.
const FIRST: [&str; 6] = [
    "terminalFocus",
    "terminalOpen",
    "previewOpen",
    "composerEmpty",
    "isWeb",
    "isDesktop",
];

/// Variables the app gives besides those of the defaults.
const RUNTIME: [&str; 10] = [
    "terminalFocus",
    "terminalOpen",
    "previewOpen",
    "composerEmpty",
    "isWeb",
    "isDesktop",
    "diffOpen",
    "sidebarFocus",
    "composerFocus",
    "threadOpen",
];

/// The title of a command, also of one this version does not know: `a.bC` is `A: B C`.
#[uniffi::export]
pub fn keybinding_title(command: String, scripts: Vec<KeybindingScript>) -> String {
    title(&command, &scripts)
}

fn title(command: &str, scripts: &[KeybindingScript]) -> String {
    if let Some(l) = line(command) {
        return l.title.into();
    }
    let b = base(command);
    if let Some(id) = b
        .strip_prefix("script.")
        .and_then(|r| r.strip_suffix(".run"))
    {
        let name = scripts.iter().find(|s| s.id == id).map_or(id, |s| &s.name);
        return format!("Run Script: {name}");
    }
    if let Some(u) = UNBOUND.iter().find(|u| u.0 == b) {
        return u.1.into();
    }
    if let Some(l) = line(b) {
        return l.title.into();
    }
    b.split('.')
        .filter(|p| !p.is_empty())
        .map(words)
        .collect::<Vec<_>>()
        .join(": ")
}

fn words(part: &str) -> String {
    let mut out = String::new();
    let mut before = ' ';
    for c in part.chars() {
        let c = if matches!(c, '-' | '_') { ' ' } else { c };
        if c.is_ascii_uppercase() && (before.is_ascii_lowercase() || before.is_ascii_digit()) {
            out.push(' ');
        }
        if before == ' ' {
            out.extend(c.to_uppercase());
        } else {
            out.push(c);
        }
        before = c;
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn is_custom(k: &Keybinding) -> bool {
    match line(&k.command) {
        Some(l) if k.id == format!("default.{}", l.id) => {
            l.shortcut != k.shortcut || l.when != k.when
        }
        _ => true,
    }
}

/// The variables the clause editor offers.
#[uniffi::export]
pub fn when_variables(list: Vec<Keybinding>) -> Vec<String> {
    let mut others = BTreeSet::new();
    let defaults = LINES.iter().map(|l| l.when);
    for clause in defaults.chain(list.iter().map(|k| k.when.as_str())) {
        others.extend(names(clause));
    }
    let others = others
        .into_iter()
        .filter(|o| !FIRST.contains(&o.as_str()) && o != "true" && o != "false");
    FIRST.iter().map(|f| f.to_string()).chain(others).collect()
}

/// Two keys of one command do not fight.
fn conflict(k: &Keybinding, same_key: &[&Keybinding], scripts: &[KeybindingScript]) -> String {
    let mine = normal(&k.when);
    if mine == "false" {
        return String::new();
    }
    let titles: BTreeSet<String> = same_key
        .iter()
        .filter(|o| base(&o.command) != base(&k.command) && normal(&o.when) == mine)
        .map(|o| title(&o.command, scripts))
        .collect();
    let titles: Vec<String> = titles.into_iter().collect();
    match titles.len() {
        0 => String::new(),
        1..=3 => format!("Conflicts with {}.", titles.join(", ")),
        _ => format!("Conflicts with {}, and more.", titles[..3].join(", ")),
    }
}

/// `known`: the variables of the defaults only. The Mac adds those of the saved list, so a typing
/// mistake makes itself known there and is never told.
fn unknown(k: &Keybinding, known: &BTreeSet<String>) -> String {
    let names: Vec<String> = names(&k.when)
        .into_iter()
        .filter(|n| {
            !known.contains(n) && !RUNTIME.contains(&n.as_str()) && n != "true" && n != "false"
        })
        .collect();
    match names.len() {
        0 => String::new(),
        1 => format!("Unknown condition: {}", names[0]),
        _ => format!("Unknown conditions: {}", names.join(", ")),
    }
}

/// The groups that have a row for `query`, in order. No group: nothing matches.
#[uniffi::export]
pub fn keybinding_rows(
    list: Vec<Keybinding>,
    scripts: Vec<KeybindingScript>,
    query: String,
) -> Vec<KeybindingGroup> {
    let rank: HashMap<&str, usize> = LINES.iter().enumerate().map(|(i, l)| (l.id, i)).collect();
    let place = |k: &Keybinding| {
        rank.get(k.command.as_str())
            .or_else(|| rank.get(base(&k.command)))
            .copied()
            .unwrap_or(usize::MAX)
    };
    let mut ordered: Vec<&Keybinding> = list.iter().collect();
    ordered.sort_by(|a, b| match place(a).cmp(&place(b)) {
        Ordering::Equal if place(a) == usize::MAX => {
            title(&a.command, &scripts).cmp(&title(&b.command, &scripts))
        }
        order => order,
    });

    let known: BTreeSet<String> = LINES.iter().flat_map(|l| names(l.when)).collect();
    let mut by_key: HashMap<String, Vec<&Keybinding>> = HashMap::new();
    for k in list.iter().filter(|k| !k.shortcut.is_empty()) {
        by_key.entry(normalize(&k.shortcut)).or_default().push(k);
    }

    let query = query.trim().to_lowercase();
    let mut groups: Vec<KeybindingGroup> = GROUPS
        .iter()
        .map(|g| KeybindingGroup {
            id: g.0.into(),
            title: g.1.into(),
            rows: vec![],
        })
        .collect();
    for k in ordered {
        let title = title(&k.command, &scripts);
        let custom = is_custom(k);
        let label = keybinding_label(k.shortcut.clone());
        let kind = if custom { "Custom" } else { "Default" };
        let texts = [&title, &k.command, &k.shortcut, &label, &k.when, kind];
        if !texts.iter().any(|t| t.to_lowercase().contains(&query)) {
            continue;
        }
        let same_key = by_key
            .get(&normalize(&k.shortcut))
            .map(Vec::as_slice)
            .unwrap_or_default();
        let row = KeybindingRow {
            title,
            caps: keybinding_caps(k.shortcut.clone()),
            custom,
            has_default: line(&k.command).is_some(),
            conflict: conflict(k, same_key, &scripts),
            unknown: unknown(k, &known),
            binding: k.clone(),
        };
        let group = group_of(&k.command);
        if let Some(g) = groups.iter_mut().find(|g| g.id == group) {
            g.rows.push(row);
        }
    }
    groups.retain(|g| !g.rows.is_empty());
    groups
}

/// What "Add keybinding" offers: every command of the defaults by title, those without a key, then
/// the scripts.
#[uniffi::export]
pub fn keybinding_choices(scripts: Vec<KeybindingScript>) -> Vec<KeybindingChoice> {
    let mut out: Vec<KeybindingChoice> = vec![];
    for l in LINES {
        let label = keybinding_label(l.shortcut.into());
        match out.iter_mut().find(|c| c.command == base(l.id)) {
            Some(c) => {
                c.keys.push(' ');
                c.keys.push_str(&label);
            }
            None => out.push(KeybindingChoice {
                command: base(l.id).into(),
                title: l.title.into(),
                keys: label,
                when: l.when.into(),
                is_script: false,
            }),
        }
    }
    out.sort_by(|a, b| a.title.cmp(&b.title));
    out.extend(UNBOUND.iter().map(|u| KeybindingChoice {
        command: u.0.into(),
        title: u.1.into(),
        keys: String::new(),
        when: u.2.into(),
        is_script: false,
    }));
    out.extend(scripts.iter().map(|s| KeybindingChoice {
        command: format!("script.{}.run", s.id),
        title: format!("Run Script: {}", s.name),
        keys: String::new(),
        when: String::new(),
        is_script: true,
    }));
    out
}

#[cfg(test)]
mod tests {
    use super::super::saved::keybinding_defaults;
    use super::*;

    fn all(list: Vec<Keybinding>, query: &str) -> Vec<KeybindingRow> {
        keybinding_rows(list, vec![], query.into())
            .into_iter()
            .flat_map(|g| g.rows)
            .collect()
    }

    #[test]
    fn the_defaults_show_no_conflict_and_no_unknown_condition() {
        let groups = keybinding_rows(keybinding_defaults(), vec![], "".into());
        let ids: Vec<&str> = groups.iter().map(|g| g.id.as_str()).collect();
        assert_eq!(
            ids,
            [
                "navigation",
                "threads",
                "composer",
                "terminal",
                "preview",
                "appearance",
                "other"
            ]
        );
        for r in groups.iter().flat_map(|g| &g.rows) {
            assert_eq!(format!("{}{}", r.conflict, r.unknown), "", "{}", r.title);
            assert!(!r.custom && r.has_default);
        }
    }

    #[test]
    fn conflicts_and_unknown_conditions_are_named() {
        let mut list = keybinding_defaults();
        list[0].shortcut = "ctrl+p".into();
        list[0].when = "!terminalFocus && typo".into();
        let rows = all(list.clone(), "command palette");
        assert_eq!(rows[0].unknown, "Unknown condition: typo");
        assert!(rows[0].custom && rows[0].conflict.is_empty());
        list[0].when = "! terminalFocus".into();
        assert_eq!(
            all(list.clone(), "command palette")[0].conflict,
            "Conflicts with File Picker: Toggle."
        );
        for c in ["thread.a", "thread.b", "thread.c"] {
            list.push(Keybinding {
                id: c.into(),
                command: c.into(),
                shortcut: "ctrl+p".into(),
                when: "!terminalFocus".into(),
            });
        }
        assert_eq!(
            all(list, "command palette")[0].conflict,
            "Conflicts with File Picker: Toggle, Thread: A, Thread: B, and more."
        );
    }

    #[test]
    fn the_search_reads_every_text_of_a_row() {
        let list = keybinding_defaults();
        assert_eq!(
            all(list.clone(), " ctrl+shift+f ")[0].title,
            "Project Search: Toggle"
        );
        assert_eq!(all(list.clone(), "custom").len(), 0);
        assert!(all(list.clone(), "usagePageOpen").len() >= 7);
        assert!(all(list, "zzz").is_empty());
    }

    #[test]
    fn titles_of_commands_without_a_line() {
        let scripts = vec![KeybindingScript {
            id: "S1".into(),
            name: "Dev server".into(),
            shortcut: "".into(),
        }];
        assert_eq!(title("script.S1.run", &scripts), "Run Script: Dev server");
        assert_eq!(title("composer.cycleHost", &[]), "Composer: Cycle Host");
        assert_eq!(
            title("thread.regenerateTitle", &[]),
            "Thread: Regenerate Title"
        );
        assert_eq!(title("chat.new", &[]), "Chat: New");
        let choices = keybinding_choices(scripts);
        assert_eq!(choices.last().unwrap().command, "script.S1.run");
        let new = choices.iter().find(|c| c.command == "chat.new").unwrap();
        assert_eq!(new.keys, "Ctrl+N Ctrl+Shift+O");
    }

    #[test]
    fn a_line_added_to_a_command_comes_after_it() {
        let mut list = keybinding_defaults();
        list.push(Keybinding {
            id: "N".into(),
            command: "commandPalette.toggle".into(),
            shortcut: "".into(),
            when: "".into(),
        });
        let rows = all(list.clone(), "");
        assert_eq!(rows[1].binding.id, "N");
        assert_eq!(when_variables(list)[0], "terminalFocus");
    }
}
