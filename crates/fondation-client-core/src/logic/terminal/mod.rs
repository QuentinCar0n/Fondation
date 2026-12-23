//! TERMINAL, and the terminal rules of DESKTOP: the group of terminals of a project, keys to
//! bytes, the grid, the screen text (`SurfaceViews.swift`, `FondationAPI+TerminalRemote.swift`,
//! `WireFrameInbox.applyTerminalGridDiff`). The app draws and reads the keys.

mod screen;
mod status;

pub use screen::*;
pub use status::*;

const MAX_PER_GROUP: usize = 4;

/// What a shortcut `terminal.*` does while a terminal has the keyboard focus.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TerminalCommand {
    New,
    SplitSideBySide,
    SplitStacked,
    Close,
    Next,
    Previous,
}

/// `command`: id of the shortcut. An unknown one opens a terminal.
#[uniffi::export]
pub fn terminal_command(command: String) -> TerminalCommand {
    match command.as_str() {
        "terminal.split" => TerminalCommand::SplitSideBySide,
        "terminal.splitVertical" => TerminalCommand::SplitStacked,
        "terminal.close" => TerminalCommand::Close,
        "terminal.next" => TerminalCommand::Next,
        "terminal.previous" => TerminalCommand::Previous,
        _ => TerminalCommand::New,
    }
}

/// The terminals of the panel.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TerminalGroup {
    pub ids: Vec<String>,
    /// Takes the focus too.
    pub active: Option<String>,
    /// One above the other, else side by side.
    pub stacked: bool,
}

/// A group after a command.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalGroupChange {
    pub group: TerminalGroup,
    /// To open on the machine (92 by 26 until the panel is measured).
    pub opened: Option<String>,
    /// To close on the machine.
    pub closed: Option<String>,
}

/// Texts of a group.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalGroupView {
    /// "Single", "Side by side", "Stacked".
    pub layout: String,
    /// "Terminal", "Terminal 2"..., in the order of the ids.
    pub names: Vec<String>,
    /// False once the group holds four terminals.
    pub can_split: bool,
    pub split_help: String,
}

/// `project_id`: the active project, for the names of new terminals. `Close` closes the active one:
/// ask first with `terminal_close_question` when the setting says so.
#[uniffi::export]
pub fn terminal_group_apply(
    mut group: TerminalGroup,
    command: TerminalCommand,
    project_id: Option<String>,
) -> TerminalGroupChange {
    let (mut opened, mut closed) = (None, None);
    match command {
        TerminalCommand::SplitSideBySide | TerminalCommand::SplitStacked
            if group.ids.len() >= MAX_PER_GROUP => {}
        TerminalCommand::New | TerminalCommand::SplitSideBySide | TerminalCommand::SplitStacked => {
            if command != TerminalCommand::New {
                group.stacked = command == TerminalCommand::SplitStacked;
            }
            let mut id = format!("term_{}", project_id.as_deref().unwrap_or("default"));
            if !group.ids.is_empty() {
                id = format!("{id}_{}", group.ids.len() + 1);
            }
            while group.ids.contains(&id) {
                id.push('x');
            }
            group.ids.push(id.clone());
            group.active = Some(id.clone());
            opened = Some(id);
        }
        TerminalCommand::Close => {
            if let Some(id) = group.active.take() {
                group.ids.retain(|t| *t != id);
                group.active = group.ids.last().cloned();
                closed = Some(id);
            }
        }
        TerminalCommand::Next | TerminalCommand::Previous => {
            let n = group.ids.len();
            if n > 1 {
                let i = group
                    .active
                    .as_ref()
                    .and_then(|a| group.ids.iter().position(|t| t == a))
                    .unwrap_or(0);
                let step = if command == TerminalCommand::Next {
                    1
                } else {
                    n - 1
                };
                group.active = Some(group.ids[(i + step) % n].clone());
            }
        }
    }
    TerminalGroupChange {
        group,
        opened,
        closed,
    }
}

#[uniffi::export]
pub fn terminal_group_view(group: TerminalGroup) -> TerminalGroupView {
    let n = group.ids.len();
    let can_split = n < MAX_PER_GROUP;
    TerminalGroupView {
        layout: match (n, group.stacked) {
            (0 | 1, _) => "Single",
            (_, true) => "Stacked",
            (_, false) => "Side by side",
        }
        .into(),
        names: (1..=n)
            .map(|i| match i {
                1 => "Terminal".into(),
                i => format!("Terminal {i}"),
            })
            .collect(),
        can_split,
        split_help: if can_split {
            "Split Terminal Horizontally".into()
        } else {
            format!("Split Terminal Horizontally (max {MAX_PER_GROUP} per group)")
        },
    }
}

/// The question before a terminal is closed (setting `pref.confirmTerminalClose`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalCloseQuestion {
    pub title: String,
    pub message: String,
    pub confirm: String,
    pub cancel: String,
}

#[uniffi::export]
pub fn terminal_close_question() -> TerminalCloseQuestion {
    TerminalCloseQuestion {
        title: "Close this terminal?".into(),
        message: "Any process still running in it is stopped.".into(),
        confirm: "Close Terminal".into(),
        cancel: "Cancel".into(),
    }
}

/// A command run in a terminal ("Run in terminal" of a code block): what to write in it. In a
/// terminal just opened, wait 600 ms first.
#[uniffi::export]
pub fn terminal_run_input(command: String) -> String {
    command + "\r"
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TerminalKey {
    Return,
    /// Backspace.
    Delete,
    Tab,
    Escape,
    Up,
    Down,
    Right,
    Left,
    /// Any other key: its characters count.
    Other,
}

/// What a key writes in the terminal. `None`: the key is not for it. `command`: the key of the
/// app's own shortcuts is held (Command on a Mac).
#[uniffi::export]
pub fn terminal_key_input(
    key: TerminalKey,
    characters: String,
    command: bool,
    control: bool,
) -> Option<String> {
    let fixed = match key {
        TerminalKey::Return => "\r",
        TerminalKey::Delete => "\u{7f}",
        TerminalKey::Tab => "\t",
        TerminalKey::Escape => "\u{1b}",
        TerminalKey::Up => "\u{1b}[A",
        TerminalKey::Down => "\u{1b}[B",
        TerminalKey::Right => "\u{1b}[C",
        TerminalKey::Left => "\u{1b}[D",
        TerminalKey::Other => "",
    };
    if !fixed.is_empty() {
        return Some(fixed.into());
    }
    if command {
        return None;
    }
    let first = characters.to_lowercase().chars().next();
    if let Some(c @ 'a'..='z') = first.filter(|_| control) {
        return Some(char::from(c as u8 - 96).to_string());
    }
    (!characters.is_empty()).then_some(characters)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalGrid {
    pub cols: u16,
    pub rows: u16,
}

/// The grid that fits a panel, with a margin of 4 points. `None` while the panel is too small.
/// `char_width`, `line_height`: of the terminal font, the height rounded up. Send it to the machine
/// when it differs from the last one and is still the same 160 ms later.
#[uniffi::export]
pub fn terminal_grid(
    width: f64,
    height: f64,
    char_width: f64,
    line_height: f64,
) -> Option<TerminalGrid> {
    if width <= 40.0 || height <= 30.0 || !width.is_finite() || !height.is_finite() {
        return None;
    }
    let count = |side: f64, cell: f64| ((side - 8.0) / cell.max(1.0)) as i64;
    Some(TerminalGrid {
        cols: count(width, char_width).clamp(20, 400) as u16,
        rows: count(height, line_height).clamp(4, 200) as u16,
    })
}

/// Lines without the blanks at their end, nor empty lines around.
fn trimmed(lines: &[String]) -> Vec<&str> {
    let lines: Vec<&str> = lines.iter().map(|l| l.trim_end()).collect();
    let Some(first) = lines.iter().position(|l| !l.is_empty()) else {
        return vec![];
    };
    let last = lines.iter().rposition(|l| !l.is_empty()).unwrap_or(first);
    lines[first..=last].to_vec()
}

/// What "Copy" takes. Empty: nothing on the screen.
#[uniffi::export]
pub fn terminal_copy_text(lines: Vec<String>) -> String {
    trimmed(&lines).join("\n")
}

/// What "Add to chat" writes in the composer; none for an empty screen.
#[uniffi::export]
pub fn terminal_chat_text(lines: Vec<String>) -> Option<String> {
    let body = trimmed(&lines).join("\n");
    (!body.is_empty()).then(|| format!("```\n{body}\n```\n"))
}

/// Whether a link of the terminal opens in the browser of the app. `open_links_in`: the setting
/// `pref.browser.openLinksIn`. Held `command` always means the system's browser.
#[uniffi::export]
pub fn terminal_link_opens_in_app(url: String, open_links_in: String, command: bool) -> bool {
    let scheme = url.split(':').next().unwrap_or_default().to_lowercase();
    open_links_in == "app" && !command && matches!(scheme.as_str(), "http" | "https")
}

/// Written from `SurfaceViews.swift`: it has no Swift tests.
#[cfg(test)]
mod tests {
    use super::*;

    fn apply(g: TerminalGroup, c: TerminalCommand) -> TerminalGroupChange {
        terminal_group_apply(g, c, Some("prj_1".into()))
    }

    #[test]
    fn shortcuts_name_the_commands() {
        assert_eq!(
            terminal_command("terminal.splitVertical".into()),
            TerminalCommand::SplitStacked
        );
        assert_eq!(terminal_command("terminal.x".into()), TerminalCommand::New);
    }

    #[test]
    fn a_group_splits_up_to_four() {
        let mut g = TerminalGroup::default();
        for c in [
            TerminalCommand::New,
            TerminalCommand::SplitSideBySide,
            TerminalCommand::SplitStacked,
            TerminalCommand::SplitSideBySide,
        ] {
            let change = apply(g, c);
            assert_eq!(change.opened, change.group.active);
            g = change.group;
        }
        assert_eq!(
            g.ids,
            ["term_prj_1", "term_prj_1_2", "term_prj_1_3", "term_prj_1_4"]
        );
        let same = apply(g.clone(), TerminalCommand::SplitStacked);
        assert_eq!((same.group, same.opened), (g.clone(), None));
        assert!(!terminal_group_view(g.clone()).can_split);
        // "New terminal" has no limit.
        assert_eq!(apply(g, TerminalCommand::New).group.ids.len(), 5);
        let no_project = terminal_group_apply(TerminalGroup::default(), TerminalCommand::New, None);
        assert_eq!(no_project.opened.as_deref(), Some("term_default"));
    }

    #[test]
    fn closing_keeps_the_last_one_and_names_never_repeat() {
        let mut g = TerminalGroup::default();
        for _ in 0..3 {
            g = apply(g, TerminalCommand::New).group;
        }
        g.active = Some("term_prj_1".into());
        let change = apply(g, TerminalCommand::Close);
        assert_eq!(change.closed.as_deref(), Some("term_prj_1"));
        assert_eq!(change.group.active.as_deref(), Some("term_prj_1_3"));
        let opened = apply(change.group, TerminalCommand::New).opened;
        assert_eq!(opened.as_deref(), Some("term_prj_1_3x"));
        let none = apply(TerminalGroup::default(), TerminalCommand::Close);
        assert_eq!(none.closed, None);
    }

    #[test]
    fn cycling_wraps_around() {
        let mut g = TerminalGroup::default();
        g = apply(g, TerminalCommand::New).group;
        assert_eq!(apply(g.clone(), TerminalCommand::Next).group, g);
        g = apply(g, TerminalCommand::SplitStacked).group;
        assert_eq!(terminal_group_view(g.clone()).layout, "Stacked");
        g = apply(g, TerminalCommand::Next).group;
        assert_eq!(g.active.as_deref(), Some("term_prj_1"));
        g = apply(g, TerminalCommand::Previous).group;
        assert_eq!(g.active.as_deref(), Some("term_prj_1_2"));
        assert_eq!(terminal_group_view(g).names, ["Terminal", "Terminal 2"]);
    }

    #[test]
    fn keys_become_bytes() {
        let key = |k| terminal_key_input(k, "x".into(), true, true).unwrap();
        assert_eq!(key(TerminalKey::Return), "\r");
        assert_eq!(key(TerminalKey::Delete), "\u{7f}");
        assert_eq!(key(TerminalKey::Left), "\u{1b}[D");
        let other =
            |s: &str, cmd, ctrl| terminal_key_input(TerminalKey::Other, s.into(), cmd, ctrl);
        assert_eq!(other("c", true, false), None);
        assert_eq!(other("C", false, true).as_deref(), Some("\u{3}"));
        assert_eq!(other("1", false, true).as_deref(), Some("1"));
        assert_eq!(other("é", false, false).as_deref(), Some("é"));
        assert_eq!(other("", false, false), None);
        assert_eq!(terminal_run_input("ls".into()), "ls\r");
    }

    #[test]
    fn the_grid_fits_and_is_bounded() {
        let grid = |w, h| terminal_grid(w, h, 7.2, 15.0).map(|g| (g.cols, g.rows));
        assert_eq!(grid(40.0, 500.0), None);
        assert_eq!(grid(500.0, 30.0), None);
        assert_eq!(grid(728.0, 308.0), Some((100, 20)));
        assert_eq!(grid(41.0, 31.0), Some((20, 4)));
        assert_eq!(grid(9_000.0, 9_000.0), Some((400, 200)));
    }

    #[test]
    fn copied_text_has_no_blank_ends() {
        let lines: Vec<String> = ["", "  ", " a  ", "", "b\t", "", ""].map(Into::into).into();
        assert_eq!(terminal_copy_text(lines.clone()), " a\n\nb");
        assert_eq!(
            terminal_chat_text(lines).as_deref(),
            Some("```\n a\n\nb\n```\n")
        );
        assert_eq!(terminal_chat_text(vec![" ".into()]), None);
    }

    #[test]
    fn links_open_where_the_setting_says() {
        let opens =
            |url: &str, pref: &str, cmd| terminal_link_opens_in_app(url.into(), pref.into(), cmd);
        assert!(opens("HTTPS://a.b", "app", false));
        assert!(!opens("https://a.b", "app", true));
        assert!(!opens("https://a.b", "system", false));
        assert!(!opens("mailto:a@b.c", "app", false));
    }
}
