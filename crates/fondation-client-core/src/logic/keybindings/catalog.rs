//! The commands that have a key by default, in the order of Settings > Keybindings.
//!
//! Windows keys follow the Mac ones with Ctrl for Command, with these rules: never Ctrl+Alt with a
//! character (AltGr on many keyboards), and in a terminal Ctrl with a letter goes to the program, so
//! the commands of the app have a second key there, with Ctrl+Shift.

/// A command and one of its default keys.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KeybindingCommand {
    /// One per line of the table: `chat.new#2` is the second key of `chat.new`.
    pub id: String,
    pub command: String,
    pub title: String,
    pub group: String,
    pub default_shortcut: String,
    pub default_when: String,
}

pub(super) struct Line {
    pub id: &'static str,
    pub title: &'static str,
    pub group: &'static str,
    pub shortcut: &'static str,
    pub when: &'static str,
    /// Shortcut and clause of the same line on the Mac.
    pub mac: Option<(&'static str, &'static str)>,
}

const fn c(
    id: &'static str,
    title: &'static str,
    group: &'static str,
    shortcut: &'static str,
    when: &'static str,
    mac: Option<(&'static str, &'static str)>,
) -> Line {
    Line {
        id,
        title,
        group,
        shortcut,
        when,
        mac,
    }
}

#[rustfmt::skip]
pub(super) const LINES: &[Line] = &[
    c("commandPalette.toggle", "Command Palette: Toggle", "navigation", "ctrl+k", "!terminalFocus", Some(("cmd+k", "!terminalFocus"))),
    c("editor.openFavorite", "Editor: Open Favorite", "navigation", "ctrl+o", "!terminalFocus", Some(("cmd+o", ""))),
    c("editor.openFavorite#2", "Editor: Open Favorite", "navigation", "ctrl+shift+o", "terminalFocus", None),
    c("filePicker.toggle", "File Picker: Toggle", "navigation", "ctrl+p", "!terminalFocus", Some(("cmd+p", "!terminalFocus"))),
    c("navigation.back", "Navigation: Back", "navigation", "ctrl+[", "!terminalFocus", Some(("cmd+[", "!terminalFocus"))),
    c("navigation.forward", "Navigation: Forward", "navigation", "ctrl+]", "!terminalFocus", Some(("cmd+]", "!terminalFocus"))),
    c("projectSearch.toggle", "Project Search: Toggle", "navigation", "ctrl+shift+f", "!terminalFocus", Some(("shift+cmd+f", "!terminalFocus"))),
    c("rightPanel.close", "Right Panel: Close", "navigation", "ctrl+w", "!terminalFocus", Some(("cmd+w", "!terminalFocus"))),
    c("rightPanel.new", "Right Panel: New", "navigation", "ctrl+t", "rightPanelOpen && !terminalFocus", Some(("cmd+t", "rightPanelOpen && !terminalFocus"))),
    c("rightPanel.toggle", "Right Panel: Toggle", "navigation", "alt+b", "!terminalFocus", Some(("alt+cmd+b", ""))),
    c("rightPanel.toggle#2", "Right Panel: Toggle", "navigation", "ctrl+shift+r", "terminalFocus", None),
    c("rightPanel.toggleMaximized", "Right Panel: Toggle Maximized", "navigation", "alt+e", "!terminalFocus", Some(("alt+cmd+e", ""))),
    c("rightPanel.toggleMaximized#2", "Right Panel: Toggle Maximized", "navigation", "ctrl+shift+e", "terminalFocus", None),
    c("sidebar.toggle", "Sidebar: Toggle", "navigation", "ctrl+b", "!terminalFocus", Some(("cmd+b", ""))),
    c("sidebar.toggle#2", "Sidebar: Toggle", "navigation", "ctrl+shift+b", "terminalFocus", None),
    c("chat.find", "Chat: Find", "threads", "ctrl+f", "!terminalFocus && !previewFocus", Some(("cmd+f", "!terminalFocus && !previewFocus"))),
    c("chat.new", "Chat: New", "threads", "ctrl+n", "!terminalFocus", Some(("cmd+n", "!terminalFocus"))),
    c("chat.new#2", "Chat: New", "threads", "ctrl+shift+o", "!terminalFocus", Some(("shift+cmd+o", "!terminalFocus"))),
    c("chat.newLocal", "Chat: New Local", "threads", "ctrl+shift+n", "!terminalFocus", Some(("shift+cmd+n", "!terminalFocus"))),
    c("chat.newWithoutProject", "Chat: New Without Project", "threads", "alt+n", "!terminalFocus", Some(("alt+cmd+n", "!terminalFocus"))),
    c("pullRequest.copyNumber", "Pull Request: Copy Number", "threads", "ctrl+shift+k", "!terminalFocus", Some(("shift+cmd+k", "!terminalFocus"))),
    c("thread.copyReference", "Pull Request: Copy Link or Thread", "threads", "ctrl+shift+c", "!terminalFocus", Some(("shift+cmd+c", "!terminalFocus"))),
    c("thread.editQueuedMessage", "Queue: Edit Last Queued Message", "threads", "alt+up", "composerFocus", Some(("alt+up", "composerFocus"))),
    c("thread.jump.1", "Thread: Jump: 1", "threads", "ctrl+1", "!modelPickerOpen && isDesktop", Some(("cmd+1", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.2", "Thread: Jump: 2", "threads", "ctrl+2", "!modelPickerOpen && isDesktop", Some(("cmd+2", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.3", "Thread: Jump: 3", "threads", "ctrl+3", "!modelPickerOpen && isDesktop", Some(("cmd+3", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.4", "Thread: Jump: 4", "threads", "ctrl+4", "!modelPickerOpen && isDesktop", Some(("cmd+4", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.5", "Thread: Jump: 5", "threads", "ctrl+5", "!modelPickerOpen && isDesktop", Some(("cmd+5", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.6", "Thread: Jump: 6", "threads", "ctrl+6", "!modelPickerOpen && isDesktop", Some(("cmd+6", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.7", "Thread: Jump: 7", "threads", "ctrl+7", "!modelPickerOpen && isDesktop", Some(("cmd+7", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.8", "Thread: Jump: 8", "threads", "ctrl+8", "!modelPickerOpen && isDesktop", Some(("cmd+8", "!modelPickerOpen && isDesktop"))),
    c("thread.jump.9", "Thread: Jump: 9", "threads", "ctrl+9", "!modelPickerOpen && isDesktop", Some(("cmd+9", "!modelPickerOpen && isDesktop"))),
    c("thread.next", "Thread: Next", "threads", "ctrl+shift+]", "", Some(("shift+cmd+]", ""))),
    c("thread.pin", "Thread: Pin", "threads", "ctrl+shift+p", "!terminalFocus", Some(("shift+cmd+p", "!terminalFocus"))),
    c("thread.previous", "Thread: Previous", "threads", "ctrl+shift+[", "", Some(("shift+cmd+[", ""))),
    c("thread.settle", "Thread: Settle", "threads", "ctrl+shift+s", "!terminalFocus", Some(("shift+cmd+s", "!terminalFocus"))),
    c("thread.archive", "Thread: Archive", "threads", "alt+a", "!terminalFocus", Some(("ctrl+cmd+a", "!terminalFocus"))),
    c("thread.steerQueuedMessage", "Queue: Send First Queued Message", "threads", "ctrl+enter", "(!terminalFocus && (!editableFocus || composerFocus)) && ((isMac || !composerFocus) || composerEmpty)", Some(("ctrl+enter", "(!terminalFocus && (!editableFocus || composerFocus)) && ((isMac || !composerFocus) || composerEmpty)"))),
    c("thread.steerQueuedMessage#2", "Queue: Send First Queued Message", "threads", "ctrl+shift+enter", "!terminalFocus", Some(("shift+cmd+enter", "!terminalFocus"))),
    c("thread.undo", "Thread: Undo", "threads", "ctrl+z", "!terminalFocus && !editableFocus", Some(("cmd+z", "!terminalFocus && !editableFocus"))),
    c("composer.branch", "Composer: Branch", "composer", "ctrl+shift+g", "!terminalFocus", Some(("shift+cmd+g", "!terminalFocus"))),
    c("composer.dictation", "Composer: Start or Finish Dictation", "composer", "ctrl+shift+d", "!terminalFocus", Some(("shift+cmd+d", "!terminalFocus"))),
    c("composer.effort", "Composer: Effort", "composer", "ctrl+shift+e", "!terminalFocus", Some(("shift+cmd+e", "!terminalFocus"))),
    c("composer.host", "Composer: Host", "composer", "ctrl+shift+h", "!terminalFocus", Some(("shift+cmd+h", "!terminalFocus"))),
    c("composer.mode", "Composer: Mode", "composer", "ctrl+shift+a", "!terminalFocus", Some(("shift+cmd+a", "!terminalFocus"))),
    c("composer.previousWorktree", "Composer: Previous Worktree", "composer", "ctrl+shift+l", "!terminalFocus", Some(("shift+cmd+l", "!terminalFocus"))),
    c("composer.sendAlternate", "Composer: Opposite Queue or Steer Action", "composer", "ctrl+enter", "(composerFocus && turnRunning) && !composerEmpty", Some(("cmd+enter", "composerFocus && turnRunning"))),
    c("composer.sendAndNewThread", "Composer: Send and Start New Thread", "composer", "ctrl+alt+enter", "composerFocus && !draftThreadRoute", Some(("alt+cmd+enter", "composerFocus && !draftThreadRoute"))),
    c("composer.sendAndNextThread", "Composer: Send and Go to Next Thread", "composer", "ctrl+enter", "((composerFocus && !draftThreadRoute) && !turnRunning) && !composerEmpty", Some(("cmd+enter", "(composerFocus && !draftThreadRoute) && !turnRunning"))),
    c("composer.sendBackground", "Composer: Start in Background", "composer", "ctrl+alt+enter", "composerFocus && draftThreadRoute", Some(("alt+cmd+enter", "composerFocus && draftThreadRoute"))),
    c("composer.sendBackground#2", "Composer: Start in Background", "composer", "ctrl+enter", "composerFocus && draftThreadRoute", Some(("cmd+enter", "composerFocus && draftThreadRoute"))),
    c("composer.stash", "Composer: Stash", "composer", "ctrl+s", "!terminalFocus", Some(("cmd+s", "!terminalFocus"))),
    c("composer.workspace", "Composer: Workspace", "composer", "ctrl+shift+x", "!terminalFocus", Some(("shift+cmd+x", "!terminalFocus"))),
    c("modelPicker.jump.1", "Model Picker: Jump: 1", "composer", "ctrl+1", "modelPickerOpen && isDesktop", Some(("cmd+1", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.2", "Model Picker: Jump: 2", "composer", "ctrl+2", "modelPickerOpen && isDesktop", Some(("cmd+2", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.3", "Model Picker: Jump: 3", "composer", "ctrl+3", "modelPickerOpen && isDesktop", Some(("cmd+3", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.4", "Model Picker: Jump: 4", "composer", "ctrl+4", "modelPickerOpen && isDesktop", Some(("cmd+4", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.5", "Model Picker: Jump: 5", "composer", "ctrl+5", "modelPickerOpen && isDesktop", Some(("cmd+5", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.6", "Model Picker: Jump: 6", "composer", "ctrl+6", "modelPickerOpen && isDesktop", Some(("cmd+6", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.7", "Model Picker: Jump: 7", "composer", "ctrl+7", "modelPickerOpen && isDesktop", Some(("cmd+7", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.8", "Model Picker: Jump: 8", "composer", "ctrl+8", "modelPickerOpen && isDesktop", Some(("cmd+8", "modelPickerOpen && isDesktop"))),
    c("modelPicker.jump.9", "Model Picker: Jump: 9", "composer", "ctrl+9", "modelPickerOpen && isDesktop", Some(("cmd+9", "modelPickerOpen && isDesktop"))),
    c("modelPicker.nextProvider", "Model Picker: Next Provider", "composer", "ctrl+shift+down", "modelPickerOpen", Some(("shift+cmd+down", "modelPickerOpen"))),
    c("modelPicker.previousProvider", "Model Picker: Previous Provider", "composer", "ctrl+shift+up", "modelPickerOpen", Some(("shift+cmd+up", "modelPickerOpen"))),
    c("modelPicker.toggle", "Model Picker: Toggle", "composer", "ctrl+shift+m", "!terminalFocus", Some(("shift+cmd+m", "!terminalFocus"))),
    c("terminal.close", "Terminal: Close", "terminal", "ctrl+shift+w", "terminalFocus", Some(("cmd+w", "terminalFocus"))),
    c("terminal.new", "Terminal: New", "terminal", "ctrl+shift+n", "terminalFocus", Some(("cmd+n", "terminalFocus"))),
    c("terminal.next", "Terminal: Next", "terminal", "ctrl+shift+]", "terminalFocus", Some(("ctrl+alt+]", "terminalFocus && !isMac"))),
    c("terminal.previous", "Terminal: Previous", "terminal", "ctrl+shift+[", "terminalFocus", Some(("ctrl+alt+[", "terminalFocus && !isMac"))),
    c("terminal.split", "Terminal: Split", "terminal", "ctrl+shift+d", "terminalFocus", Some(("cmd+d", "terminalFocus"))),
    c("terminal.splitVertical", "Terminal: Split Vertical", "terminal", "alt+shift+d", "terminalFocus", Some(("shift+cmd+d", "terminalFocus"))),
    c("terminal.toggle", "Terminal: Toggle", "terminal", "ctrl+j", "!terminalFocus", Some(("cmd+j", ""))),
    c("terminal.toggle#2", "Terminal: Toggle", "terminal", "ctrl+shift+j", "terminalFocus", None),
    c("diff.toggle", "Diff: Toggle", "preview", "ctrl+d", "!terminalFocus", Some(("cmd+d", "!terminalFocus"))),
    c("preview.find", "Preview: Find on Page", "preview", "ctrl+f", "previewFocus", Some(("cmd+f", "previewFocus"))),
    c("preview.focusUrl", "Preview: Focus URL", "preview", "ctrl+l", "previewFocus", Some(("cmd+l", "previewFocus"))),
    c("preview.refresh", "Preview: Refresh", "preview", "ctrl+r", "previewFocus", Some(("cmd+r", "previewFocus"))),
    c("preview.resetZoom", "Preview: Reset Zoom", "preview", "ctrl+0", "previewFocus", Some(("cmd+0", "previewFocus"))),
    c("preview.toggle", "Preview: Toggle", "preview", "ctrl+shift+j", "!terminalFocus", Some(("shift+cmd+j", ""))),
    c("preview.zoomIn", "Preview: Zoom In", "preview", "ctrl+plus", "previewFocus", Some(("cmd+plus", "previewFocus"))),
    c("preview.zoomIn#2", "Preview: Zoom In", "preview", "ctrl+=", "previewFocus", Some(("cmd+=", "previewFocus"))),
    c("preview.zoomOut", "Preview: Zoom Out", "preview", "ctrl+-", "previewFocus", Some(("cmd+-", "previewFocus"))),
    c("appearance.cycle", "Appearance: Cycle", "appearance", "alt+shift+a", "!terminalFocus", Some(("alt+shift+cmd+a", "!terminalFocus"))),
    c("theme.select", "Theme: Select", "appearance", "alt+t", "!terminalFocus", Some(("alt+cmd+a", "!terminalFocus"))),
    c("themeEditor.toggle", "Theme Editor: Toggle", "appearance", "alt+shift+t", "!terminalFocus", Some(("alt+shift+cmd+t", ""))),
    c("threadPanel.toggle", "Thread Panel: Toggle", "other", "ctrl+shift+b", "!terminalFocus", Some(("shift+cmd+b", "!terminalFocus"))),
    c("usage.open", "Usage: Toggle", "other", "ctrl+u", "!terminalFocus", Some(("cmd+u", "!terminalFocus"))),
    c("usage.cost", "Usage: Cost", "other", "c", "usagePageOpen", Some(("c", "usagePageOpen"))),
    c("usage.tokens", "Usage: Tokens", "other", "t", "usagePageOpen", Some(("t", "usagePageOpen"))),
    c("usage.limits", "Usage: Limits", "other", "l", "usagePageOpen", Some(("l", "usagePageOpen"))),
    c("usage.period.day", "Usage: Period: Past 24h", "other", "ctrl+shift+1", "usagePageOpen", Some(("shift+cmd+1", "usagePageOpen"))),
    c("usage.period.week", "Usage: Period: 7 days", "other", "ctrl+shift+2", "usagePageOpen", Some(("shift+cmd+2", "usagePageOpen"))),
    c("usage.period.month", "Usage: Period: 30 days", "other", "ctrl+shift+3", "usagePageOpen", Some(("shift+cmd+3", "usagePageOpen"))),
    c("usage.period.quarter", "Usage: Period: 90 days", "other", "ctrl+shift+4", "usagePageOpen", Some(("shift+cmd+4", "usagePageOpen"))),
    c("view.reopenClosed", "Reopen Closed Tab", "other", "ctrl+shift+t", "", Some(("shift+cmd+t", ""))),
    c("workspace.focusNext", "Focus Next Workspace Area", "other", "f6", "", Some(("f6", ""))),
    c("workspace.focusNext#2", "Focus Next Workspace Area", "other", "ctrl+f6", "", Some(("cmd+f6", ""))),
    c("workspace.focusPrevious", "Focus Previous Workspace Area", "other", "ctrl+shift+f6", "", Some(("shift+cmd+f6", ""))),
    c("workspace.focusPrevious#2", "Focus Previous Workspace Area", "other", "shift+f6", "", Some(("shift+f6", ""))),
];

/// Commands without a default key, offered by "Add keybinding": id, title, clause.
pub(super) const UNBOUND: &[(&str, &str, &str)] = &[
    (
        "composer.cycleHost",
        "Composer: Cycle Host",
        "!terminalFocus",
    ),
    (
        "composer.increaseEffort",
        "Composer: Increase Effort",
        "!terminalFocus",
    ),
    (
        "composer.decreaseEffort",
        "Composer: Decrease Effort",
        "!terminalFocus",
    ),
];

/// Groups in display order: id, title, first words of the commands that belong to them.
pub(super) const GROUPS: &[(&str, &str, &[&str])] = &[
    (
        "navigation",
        "Navigation",
        &[
            "navigation",
            "sidebar",
            "rightPanel",
            "commandPalette",
            "filePicker",
            "projectSearch",
            "editor",
        ],
    ),
    ("threads", "Threads", &["thread", "chat", "pullRequest"]),
    ("composer", "Composer", &["composer", "modelPicker"]),
    ("terminal", "Terminal", &["terminal"]),
    ("preview", "Preview & diff", &["preview", "diff"]),
    (
        "appearance",
        "Appearance",
        &["theme", "appearance", "themeEditor"],
    ),
    ("scripts", "Project scripts", &["script"]),
    ("other", "Other", &[]),
];

/// `chat.new#2` is `chat.new`.
#[uniffi::export]
pub fn keybinding_base_command(id: String) -> String {
    base(&id).to_string()
}

pub(super) fn base(id: &str) -> &str {
    id.split('#').find(|p| !p.is_empty()).unwrap_or(id)
}

pub(super) fn line(id: &str) -> Option<&'static Line> {
    LINES.iter().find(|l| l.id == id)
}

#[uniffi::export]
pub fn keybinding_commands() -> Vec<KeybindingCommand> {
    LINES
        .iter()
        .map(|l| KeybindingCommand {
            id: l.id.into(),
            command: base(l.id).into(),
            title: l.title.into(),
            group: l.group.into(),
            default_shortcut: l.shortcut.into(),
            default_when: l.when.into(),
        })
        .collect()
}

pub(super) fn group_of(id: &str) -> &'static str {
    if let Some(l) = line(id) {
        return l.group;
    }
    let first = base(id).split('.').next().unwrap_or("");
    GROUPS
        .iter()
        .find(|(_, _, words)| words.contains(&first))
        .map_or("other", |g| g.0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::keybindings::when_is_true;
    use std::collections::HashSet;

    #[test]
    fn ids_are_unique_and_groups_exist() {
        let ids: HashSet<_> = LINES.iter().map(|l| l.id).collect();
        assert_eq!(ids.len(), LINES.len());
        for l in LINES {
            assert!(GROUPS.iter().any(|g| g.0 == l.group), "{}", l.id);
        }
        // Every line of the Mac but the second keys of terminal.next and terminal.previous, which
        // are for a Mac only.
        assert_eq!(LINES.iter().filter(|l| l.mac.is_some()).count(), 94);
    }

    #[test]
    fn no_key_types_a_character() {
        for l in LINES {
            let parts: Vec<_> = l.shortcut.split('+').collect();
            let key = *parts.last().unwrap();
            let alt_gr = parts.contains(&"ctrl") && parts.contains(&"alt");
            assert!(!alt_gr || key.len() > 1, "{} is AltGr", l.id);
            assert!(!parts.contains(&"cmd"), "{}", l.id);
        }
    }

    #[test]
    fn a_terminal_keeps_ctrl_or_alt_with_a_letter() {
        for l in LINES {
            let mut parts = l.shortcut.split('+');
            let modifier = parts.next();
            let letter = parts
                .next()
                .is_some_and(|k| k.len() == 1 && k.as_bytes()[0].is_ascii_alphabetic());
            if letter && matches!(modifier, Some("ctrl" | "alt")) {
                let in_terminal = vec!["isDesktop".into(), "terminalFocus".into()];
                assert!(
                    !when_is_true(l.when.into(), in_terminal),
                    "{} takes {} from the program",
                    l.id,
                    l.shortcut
                );
            }
        }
    }

    #[test]
    fn a_command_without_a_line_has_the_group_of_its_first_word() {
        assert_eq!(group_of("thread.stop"), "threads");
        assert_eq!(group_of("script.x.run"), "scripts");
        assert_eq!(group_of("whatever"), "other");
        assert_eq!(base("chat.new#2"), "chat.new");
    }
}
