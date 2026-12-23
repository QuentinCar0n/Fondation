//! The saved list, and which command a key runs.

use serde::{Deserialize, Serialize};

use super::catalog::{LINES, base, line};
use super::when::holds;

/// One line of `keybindings.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct Keybinding {
    /// `default.<command id>` for a line of the defaults, else any unique text.
    pub id: String,
    pub command: String,
    /// Empty: no key.
    pub shortcut: String,
    /// Empty: always.
    pub when: String,
}

/// A script of a project that has a key.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KeybindingScript {
    pub id: String,
    pub name: String,
    /// The Mac writes glyphs here ("⌘⇧R"); both forms are read. Empty: no key.
    pub shortcut: String,
}

const MODIFIERS: [&str; 3] = ["ctrl", "alt", "shift"];

fn glyph(c: char) -> Option<&'static str> {
    match c {
        '⌃' | '⌘' => Some("ctrl"),
        '⌥' => Some("alt"),
        '⇧' => Some("shift"),
        '↩' => Some("enter"),
        _ => None,
    }
}

fn one_name(word: &str) -> &str {
    match word {
        "cmd" | "command" | "control" => "ctrl",
        "option" | "opt" => "alt",
        "return" => "enter",
        "plus" => "=",
        other => other,
    }
}

/// The parts of a shortcut in one spelling: the modifiers in order, then the key.
fn parts(shortcut: &str) -> Vec<String> {
    let mut spaced = String::new();
    for c in shortcut.trim().to_lowercase().chars() {
        match glyph(c) {
            Some(name) => {
                spaced.push('+');
                spaced.push_str(name);
                spaced.push('+');
            }
            None => spaced.push(c),
        }
    }
    let words: Vec<&str> = spaced
        .split('+')
        .filter(|w| !w.is_empty())
        .map(one_name)
        .collect();
    let modifiers = MODIFIERS.iter().filter(|m| words.contains(m)).copied();
    let keys = words.iter().filter(|w| !MODIFIERS.contains(w)).copied();
    modifiers.chain(keys).map(str::to_string).collect()
}

/// `Cmd+Shift+K` and `shift+cmd+k` are `ctrl+shift+k`.
#[uniffi::export]
pub fn keybinding_normalize(shortcut: String) -> String {
    normalize(&shortcut)
}

pub(super) fn normalize(shortcut: &str) -> String {
    parts(shortcut).join("+")
}

/// One text per keycap: `Ctrl`, `Shift`, `K`. Empty without a key.
#[uniffi::export]
pub fn keybinding_caps(shortcut: String) -> Vec<String> {
    let plus = shortcut.to_lowercase().split('+').any(|p| p == "plus");
    parts(&shortcut)
        .into_iter()
        .map(|p| match p.as_str() {
            "=" if plus => "+".into(),
            "escape" => "Esc".into(),
            _ => {
                let mut rest = p.chars();
                let first = rest.next().into_iter().flat_map(char::to_uppercase);
                first.collect::<String>() + rest.as_str()
            }
        })
        .collect()
}

/// `Ctrl+Shift+K`, or `Unassigned`.
#[uniffi::export]
pub fn keybinding_label(shortcut: String) -> String {
    let caps = keybinding_caps(shortcut);
    if caps.is_empty() {
        "Unassigned".into()
    } else {
        caps.join("+")
    }
}

#[uniffi::export]
pub fn keybinding_defaults() -> Vec<Keybinding> {
    LINES
        .iter()
        .map(|l| Keybinding {
            id: format!("default.{}", l.id),
            command: l.id.into(),
            shortcut: l.shortcut.into(),
            when: l.when.into(),
        })
        .collect()
}

/// The saved text; the defaults when it is empty. `None`: it cannot be read, use the defaults and
/// say so.
#[uniffi::export]
pub fn keybindings_read(json: String) -> Option<Vec<Keybinding>> {
    if json.trim().is_empty() {
        return Some(keybinding_defaults());
    }
    serde_json::from_str(&json).ok()
}

#[uniffi::export]
pub fn keybindings_write(list: Vec<Keybinding>) -> String {
    serde_json::to_string_pretty(&list).unwrap_or_else(|_| "[]".into())
}

/// The list a Mac saved, for an app that has none of its own: what is a default there is the
/// default here, and what the user changed is kept with Ctrl for Command. `None`: not a list.
#[uniffi::export]
pub fn keybindings_from_mac(json: String) -> Option<Vec<Keybinding>> {
    let saved: Vec<Keybinding> = serde_json::from_str(&json).ok()?;
    let mut out = keybinding_defaults();
    for mut k in saved {
        let known = line(&k.command).and_then(|l| l.mac);
        let is_default = k.id == format!("default.{}", k.command);
        if is_default && known == Some((k.shortcut.as_str(), k.when.as_str())) {
            continue;
        }
        k.shortcut = normalize(&k.shortcut);
        match out.iter_mut().find(|o| o.id == k.id) {
            Some(o) => *o = k,
            // The keys of a terminal on a Mac.
            None if is_default && k.when.contains("isMac") => {}
            None => out.push(k),
        }
    }
    Some(out)
}

/// The command a pressed key runs, or `None`. `flags`: what is true now. The keys of the project's
/// scripts come first; then the last line whose clause holds.
#[uniffi::export]
pub fn keybinding_command(
    list: Vec<Keybinding>,
    scripts: Vec<KeybindingScript>,
    shortcut: String,
    flags: Vec<String>,
) -> Option<String> {
    let pressed = normalize(&shortcut);
    if pressed.is_empty() {
        return None;
    }
    if let Some(s) = scripts.iter().find(|s| normalize(&s.shortcut) == pressed) {
        return Some(format!("script.{}.run", s.id));
    }
    list.iter()
        .rfind(|k| normalize(&k.shortcut) == pressed && holds(&k.when, &flags))
        .map(|k| base(&k.command).to_string())
}

/// The key to show beside a command in a menu: its first line, when it has one.
#[uniffi::export]
pub fn keybinding_hint(list: Vec<Keybinding>, command: String) -> Option<String> {
    list.iter()
        .find(|k| base(&k.command) == command)
        .filter(|k| !k.shortcut.is_empty())
        .map(|k| keybinding_label(k.shortcut.clone()))
}

/// Puts a line without a key after the last one of the same command.
#[uniffi::export]
pub fn keybindings_add(
    mut list: Vec<Keybinding>,
    id: String,
    command: String,
    when: String,
) -> Vec<Keybinding> {
    let at = list
        .iter()
        .rposition(|k| base(&k.command) == base(&command))
        .map_or(list.len(), |i| i + 1);
    let shortcut = String::new();
    list.insert(
        at,
        Keybinding {
            id,
            command,
            shortcut,
            when,
        },
    );
    list
}

/// Removes a line; a line of the defaults goes back to its default key instead.
#[uniffi::export]
pub fn keybindings_remove(mut list: Vec<Keybinding>, id: String) -> Vec<Keybinding> {
    let Some(at) = list.iter().position(|k| k.id == id) else {
        return list;
    };
    match line(&list[at].command) {
        Some(l) if id == format!("default.{}", l.id) => {
            list[at].shortcut = l.shortcut.into();
            list[at].when = l.when.into();
        }
        _ => {
            list.remove(at);
        }
    }
    list
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &str) -> String {
        v.into()
    }

    fn press(key: &str, flags: &[&str]) -> Option<String> {
        let mut flags: Vec<String> = flags.iter().map(|f| s(f)).collect();
        flags.push(s("isDesktop"));
        keybinding_command(keybinding_defaults(), vec![], s(key), flags)
    }

    #[test]
    fn one_spelling() {
        assert_eq!(keybinding_normalize(s("shift+cmd+K")), "ctrl+shift+k");
        assert_eq!(keybinding_normalize(s("⌘⇧R")), "ctrl+shift+r");
        assert_eq!(keybinding_normalize(s("Option+Return")), "alt+enter");
        assert_eq!(keybinding_normalize(s("ctrl+plus")), "ctrl+=");
        assert_eq!(keybinding_label(s("shift+cmd+k")), "Ctrl+Shift+K");
        assert_eq!(keybinding_label(s("ctrl+plus")), "Ctrl++");
        assert_eq!(keybinding_label(s("alt+up")), "Alt+Up");
        assert_eq!(keybinding_label(s("shift+f6")), "Shift+F6");
        assert_eq!(keybinding_label(s("")), "Unassigned");
        assert_eq!(keybinding_caps(s("ctrl+enter")), ["Ctrl", "Enter"]);
        // A key that is not ASCII is shown, not a crash.
        assert_eq!(keybinding_caps(s("ctrl+é")), ["Ctrl", "É"]);
    }

    #[test]
    fn the_last_line_that_holds_wins() {
        assert_eq!(press("ctrl+w", &[]).as_deref(), Some("rightPanel.close"));
        assert_eq!(press("ctrl+w", &["terminalFocus"]), None);
        assert_eq!(
            press("ctrl+shift+w", &["terminalFocus"]).as_deref(),
            Some("terminal.close")
        );
        assert_eq!(press("ctrl+3", &[]).as_deref(), Some("thread.jump.3"));
        assert_eq!(
            press("ctrl+3", &["modelPickerOpen"]).as_deref(),
            Some("modelPicker.jump.3")
        );
        assert_eq!(press("ctrl+f", &[]).as_deref(), Some("chat.find"));
        assert_eq!(
            press("ctrl+f", &["previewFocus"]).as_deref(),
            Some("preview.find")
        );
        assert_eq!(
            press("ctrl+shift+]", &["terminalFocus"]).as_deref(),
            Some("terminal.next")
        );
        assert_eq!(press("c", &[]), None);
        assert_eq!(
            press("c", &["usagePageOpen"]).as_deref(),
            Some("usage.cost")
        );
    }

    #[test]
    fn an_empty_composer_sends_the_queue_and_a_full_one_the_message() {
        let mut flags = vec!["composerFocus", "editableFocus", "turnRunning"];
        assert_eq!(
            press("ctrl+enter", &flags).as_deref(),
            Some("composer.sendAlternate")
        );
        flags.push("composerEmpty");
        assert_eq!(
            press("ctrl+enter", &flags).as_deref(),
            Some("thread.steerQueuedMessage")
        );
    }

    #[test]
    fn scripts_come_first() {
        let scripts = vec![KeybindingScript {
            id: s("S1"),
            name: s("Run"),
            shortcut: s("⌘K"),
        }];
        assert_eq!(
            keybinding_command(keybinding_defaults(), scripts, s("ctrl+k"), vec![]).as_deref(),
            Some("script.S1.run")
        );
    }

    #[test]
    fn saved_lists() {
        assert_eq!(keybindings_read(s("")).unwrap(), keybinding_defaults());
        assert_eq!(keybindings_read(s("[{")), None);
        let list = keybinding_defaults();
        assert_eq!(
            keybindings_read(keybindings_write(list.clone())),
            Some(list)
        );
    }

    #[test]
    fn a_mac_list_gives_the_windows_defaults_and_keeps_the_changes() {
        let mac = r#"[
          {"id":"default.rightPanel.toggle","command":"rightPanel.toggle","shortcut":"alt+cmd+b","when":""},
          {"id":"default.chat.new","command":"chat.new","shortcut":"cmd+y","when":"!terminalFocus"},
          {"id":"default.terminal.next#2","command":"terminal.next#2","shortcut":"shift+cmd+]","when":"terminalFocus && isMac"},
          {"id":"X","command":"thread.stop","shortcut":"cmd+.","when":""}]"#;
        let list = keybindings_from_mac(mac.into()).unwrap();
        let of = |id: &str| {
            list.iter()
                .find(|k| k.id == id)
                .map(|k| k.shortcut.as_str())
        };
        assert_eq!(of("default.rightPanel.toggle"), Some("alt+b"));
        assert_eq!(of("default.chat.new"), Some("ctrl+y"));
        assert_eq!(of("default.terminal.next#2"), None);
        assert_eq!(of("X"), Some("ctrl+."));
        assert_eq!(list.len(), LINES.len() + 1);
        assert_eq!(keybindings_from_mac(s("{}")), None);
    }

    #[test]
    fn lines_are_added_and_removed() {
        let list = keybindings_add(keybinding_defaults(), s("N"), s("chat.new"), s(""));
        let at = list.iter().position(|k| k.id == "N").unwrap();
        assert_eq!(list[at - 1].command, "chat.new#2");
        let list = keybindings_remove(list, s("N"));
        assert_eq!(list, keybinding_defaults());

        let mut changed = keybinding_defaults();
        changed[0].shortcut = s("ctrl+9");
        assert_eq!(
            keybindings_remove(changed, s("default.commandPalette.toggle")),
            keybinding_defaults()
        );
        assert_eq!(
            keybinding_hint(keybinding_defaults(), s("sidebar.toggle")).as_deref(),
            Some("Ctrl+B")
        );
        assert_eq!(
            keybinding_hint(keybinding_defaults(), s("thread.stop")),
            None
        );
    }
}
