//! The icon a person chose for a project (`ProjectIconPicker.swift`): its stored value, the colors,
//! the emoji proposed, what may be typed.

use unicode_properties::{EmojiStatus, UnicodeEmoji};

use crate::logic::swift;

/// The setting for the icon of a project, by its id, and the copy for the badges that know only
/// its name.
#[uniffi::export]
pub fn project_icon_keys(project_id: String, name: String) -> Vec<String> {
    vec![
        format!("pref.project.icon.{project_id}"),
        format!("pref.project.iconByName.{name}"),
    ]
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ProjectIconChoice {
    /// An icon of the Lucide set, by its name.
    Lucide {
        name: String,
        color: String,
    },
    Emoji {
        emoji: String,
    },
    Monogram {
        letters: String,
        color: String,
    },
    /// An image on this computer.
    File {
        path: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectIconColor {
    pub value: String,
    pub label: String,
    pub color: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectIconEmoji {
    pub emoji: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectIconEmojiSection {
    pub title: String,
    pub items: Vec<ProjectIconEmoji>,
}

/// The stored value, `None` when nothing is chosen.
#[uniffi::export]
pub fn project_icon_choice(stored: String) -> Option<ProjectIconChoice> {
    let (kind, value) = stored.split_once(':')?;
    let (text, color) = match value.split_once('|') {
        Some((t, c)) if !c.is_empty() => (t.to_string(), c.to_string()),
        Some((t, _)) => (t.to_string(), "gray".into()),
        None => (value.to_string(), "gray".into()),
    };
    Some(match kind {
        "lucide" => ProjectIconChoice::Lucide { name: text, color },
        "emoji" => ProjectIconChoice::Emoji {
            emoji: value.into(),
        },
        "mono" => ProjectIconChoice::Monogram {
            letters: text,
            color,
        },
        "file" => ProjectIconChoice::File { path: value.into() },
        _ => return None,
    })
}

/// What to store for a choice.
#[uniffi::export]
pub fn project_icon_choice_text(choice: ProjectIconChoice) -> String {
    match choice {
        ProjectIconChoice::Lucide { name, color } => format!("lucide:{name}|{color}"),
        ProjectIconChoice::Emoji { emoji } => format!("emoji:{emoji}"),
        ProjectIconChoice::Monogram { letters, color } => format!("mono:{letters}|{color}"),
        ProjectIconChoice::File { path } => format!("file:{path}"),
    }
}

/// The first one is the default, and stands for a color that is not known.
#[uniffi::export]
pub fn project_icon_colors() -> Vec<ProjectIconColor> {
    [
        ("Gray", 0x71717A),
        ("Red", 0xEF4444),
        ("Orange", 0xF97316),
        ("Amber", 0xF59E0B),
        ("Yellow", 0xEAB308),
        ("Lime", 0x84CC16),
        ("Green", 0x22C55E),
        ("Teal", 0x14B8A6),
        ("Sky", 0x0EA5E9),
        ("Blue", 0x3B82F6),
        ("Violet", 0x8B5CF6),
        ("Pink", 0xEC4899),
    ]
    .into_iter()
    .map(|(label, color)| ProjectIconColor {
        value: label.to_lowercase(),
        label: label.into(),
        color,
    })
    .collect()
}

#[uniffi::export]
pub fn project_icon_emojis() -> Vec<ProjectIconEmojiSection> {
    const SECTIONS: [(&str, &[(&str, &str)]); 3] = [
        (
            "Work and tech",
            &[
                ("💻", "Computer"),
                ("🖥️", "Desktop"),
                ("⌨️", "Keyboard"),
                ("📱", "Mobile"),
                ("🌐", "Web"),
                ("🤖", "Robot"),
                ("🧠", "Brain"),
                ("⚙️", "Gear"),
                ("🛠️", "Tools"),
                ("🧪", "Test tube"),
                ("🗄️", "Database"),
                ("☁️", "Cloud"),
                ("📦", "Package"),
                ("🔒", "Lock"),
            ],
        ),
        (
            "Ideas and status",
            &[
                ("🚀", "Rocket"),
                ("✨", "Sparkles"),
                ("⚡", "Lightning"),
                ("🔥", "Fire"),
                ("💡", "Idea"),
                ("🧩", "Puzzle"),
                ("📊", "Chart"),
                ("📚", "Books"),
            ],
        ),
        (
            "Fun and life",
            &[
                ("🎮", "Game"),
                ("🎵", "Music"),
                ("🎬", "Movie"),
                ("🖼️", "Picture"),
                ("🛍️", "Shopping"),
                ("🦄", "Unicorn"),
                ("🐙", "Octopus"),
                ("🌱", "Seedling"),
            ],
        ),
    ];
    SECTIONS
        .iter()
        .map(|(title, items)| ProjectIconEmojiSection {
            title: title.to_string(),
            items: items
                .iter()
                .map(|(emoji, label)| ProjectIconEmoji {
                    emoji: emoji.to_string(),
                    label: label.to_string(),
                })
                .collect(),
        })
        .collect()
}

/// What was typed for a monogram: one or two letters or digits, in capitals; `None` for the rest.
#[uniffi::export]
pub fn project_icon_letters(typed: String) -> Option<String> {
    let t = swift::trim(&typed).to_uppercase();
    let n = t.chars().count();
    ((1..=2).contains(&n) && t.chars().all(char::is_alphanumeric)).then_some(t)
}

/// What was pasted as an emoji: exactly one, else `None`.
#[uniffi::export]
pub fn project_icon_emoji(typed: String) -> Option<String> {
    let t = swift::trim(&typed);
    if t.is_empty() || swift::prefix(t, 1).len() != t.len() {
        return None;
    }
    let drawn = |c: char| {
        matches!(
            c.emoji_status(),
            EmojiStatus::EmojiPresentation
                | EmojiStatus::EmojiPresentationAndModifierBase
                | EmojiStatus::EmojiPresentationAndEmojiComponent
                | EmojiStatus::EmojiPresentationAndModifierAndEmojiComponent
        ) || c > '\u{238C}' && c.is_emoji_char()
    };
    t.chars().any(drawn).then(|| t.into())
}

/// "From {origin}" beside the title of a thread an agent of another machine started; `None` for the
/// other origins, which have their own mark.
#[uniffi::export]
pub fn thread_origin_label(link_origin: Option<String>) -> Option<String> {
    let origin = link_origin?;
    if origin == "mcp_launch" {
        return Some("MCP".into());
    }
    let machine = origin.strip_prefix("linked:")?;
    (!machine.is_empty()).then(|| machine.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_choice_is_stored_and_read_back() {
        for stored in [
            "lucide:git-branch|teal",
            "emoji:🚀",
            "mono:FA|red",
            "file:C:\\a|b.png",
        ] {
            let choice = project_icon_choice(stored.into()).unwrap();
            assert_eq!(project_icon_choice_text(choice), stored);
        }
        let without_color = project_icon_choice("lucide:bot".into()).unwrap();
        assert_eq!(project_icon_choice_text(without_color), "lucide:bot|gray");
        assert_eq!(project_icon_choice("".into()), None);
        assert_eq!(project_icon_choice("other:x".into()), None);
    }

    #[test]
    fn letters_and_emoji_that_are_typed() {
        let letters = |s: &str| project_icon_letters(s.into());
        assert_eq!(letters(" fa "), Some("FA".into()));
        assert_eq!(letters("é1"), Some("É1".into()));
        assert_eq!(letters("abc"), None);
        assert_eq!(letters("a-"), None);
        assert_eq!(letters(" "), None);
        let emoji = |s: &str| project_icon_emoji(s.into());
        assert_eq!(emoji(" 🦊 "), Some("🦊".into()));
        assert_eq!(emoji("⚙️"), Some("⚙️".into()));
        assert_eq!(emoji("👩‍💻"), Some("👩‍💻".into()));
        assert_eq!(emoji("🦊🦊"), None);
        assert_eq!(emoji("7"), None);
        assert_eq!(emoji("a"), None);
        for section in project_icon_emojis() {
            // The keyboard is below the first character the Mac app takes when it is pasted.
            for e in section.items.into_iter().filter(|e| e.label != "Keyboard") {
                assert_eq!(emoji(&e.emoji), Some(e.emoji.clone()));
            }
        }
    }

    #[test]
    fn where_a_thread_comes_from() {
        let label = |s: &str| thread_origin_label(Some(s.into()));
        assert_eq!(label("linked:Studio"), Some("Studio".into()));
        assert_eq!(label("mcp_launch"), Some("MCP".into()));
        assert_eq!(label("linked:"), None);
        assert_eq!(label("fork"), None);
        assert_eq!(thread_origin_label(None), None);
    }
}
