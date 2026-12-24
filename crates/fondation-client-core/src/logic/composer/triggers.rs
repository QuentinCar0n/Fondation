//! The menus of the message field on a computer (`ComposerTriggers.swift`): `@` files, `/` commands,
//! `$` skills, `#` pull requests and the language after three backticks. Places in the text are in
//! UTF-16 units, as the text fields of Windows and Android count.

use serde::Deserialize;

use super::{ComposerCatalog, ComposerCatalogEntry, ProjectPathEntry};
use crate::logic::swift;

const MOST: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ComposerTriggerKind {
    Mention,
    Slash,
    Skill,
    PullRequest,
    CodeLanguage,
}

impl ComposerTriggerKind {
    fn of(c: char) -> Option<Self> {
        Some(match c {
            '@' => Self::Mention,
            '/' => Self::Slash,
            '$' => Self::Skill,
            '#' => Self::PullRequest,
            '`' => Self::CodeLanguage,
            _ => return None,
        })
    }
}

/// The word being typed that opens a menu.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerTrigger {
    pub kind: ComposerTriggerKind,
    /// Without the character that opened it.
    pub query: String,
    /// The whole word, that character included.
    pub start: u32,
    pub end: u32,
}

/// The words of a menu.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerTriggerTexts {
    /// The name of the list.
    pub title: String,
    pub empty: String,
    pub loading: String,
}

/// A command the app runs itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BuiltinCommand {
    Model,
    Side,
    Btw,
    Clear,
    Compact,
    Fork,
    Settle,
}

const BUILTINS: [(BuiltinCommand, &str, &str); 7] = [
    (
        BuiltinCommand::Model,
        "model",
        "Switch response model for this thread",
    ),
    (
        BuiltinCommand::Side,
        "side",
        "Ask a side question in a new side chat",
    ),
    (BuiltinCommand::Btw, "btw", "Same as /side"),
    (BuiltinCommand::Clear, "clear", "Start a fresh session"),
    (
        BuiltinCommand::Compact,
        "compact",
        "Compact the conversation to free context",
    ),
    (
        BuiltinCommand::Fork,
        "fork",
        "Fork this thread into a new one",
    ),
    (BuiltinCommand::Settle, "settle", "Settle this thread"),
];

/// `/side why?`: the command and what follows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TypedCommand {
    pub command: BuiltinCommand,
    pub argument: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ComposerItemIcon {
    Nothing,
    Folder,
    File,
    /// `open`, `draft`, `closed` or `merged`.
    PullRequest {
        state: String,
    },
}

/// Where a skill comes from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SkillSource {
    App,
    Repo,
    Project,
    Personal,
    System,
    Provider,
}

impl SkillSource {
    fn of(scope: &str) -> Self {
        match scope {
            "app" => Self::App,
            "repo" => Self::Repo,
            "project" => Self::Project,
            "personal" => Self::Personal,
            "system" => Self::System,
            _ => Self::Provider,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::App => "App",
            Self::Repo => "Repo",
            Self::Project => "Project",
            Self::Personal => "Personal",
            Self::System => "System",
            Self::Provider => "Provider",
        }
    }
}

/// One line of a menu.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerTriggerItem {
    pub id: String,
    pub title: String,
    /// Before the title, muted: "/skill:".
    pub title_prefix: String,
    pub subtitle: String,
    pub icon: ComposerItemIcon,
    pub source: Option<SkillSource>,
    /// "Personal", or "Personal Skill" in the menu of the skills.
    pub source_label: String,
    /// The header above this line: the source of the skills that follow.
    pub header: Option<String>,
    /// The text that takes the place of the word; `None` for a command that runs at once.
    pub insert: Option<String>,
    pub command: Option<BuiltinCommand>,
    /// File of the instructions, for "View instructions".
    pub instructions: String,
}

impl ComposerTriggerItem {
    fn new(id: String, title: &str, subtitle: &str) -> Self {
        Self {
            id,
            title: title.into(),
            title_prefix: String::new(),
            subtitle: subtitle.into(),
            icon: ComposerItemIcon::Nothing,
            source: None,
            source_label: String::new(),
            header: None,
            insert: None,
            command: None,
            instructions: String::new(),
        }
    }
}

/// A pull request of `GET /api/projects/{id}/prs`, as far as the menu needs it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ComposerPullRequest {
    pub number: u64,
    pub title: String,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub is_draft: bool,
}

/// The pull requests of a project; empty when unreadable.
#[uniffi::export]
pub fn composer_pull_requests(body: String) -> Vec<ComposerPullRequest> {
    serde_json::from_str(&body).unwrap_or_default()
}

/// What the menus list, as far as it is known.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ComposerSources {
    pub paths: Vec<ProjectPathEntry>,
    pub catalog: ComposerCatalog,
    pub pull_requests: Vec<ComposerPullRequest>,
    /// The setting, and off in the simple interface.
    pub skills_in_slash_menu: bool,
}

/// The menu that the word before the cursor opens. The word starts the text or follows a blank;
/// `/` and the backticks only start a line, so that a path opens nothing.
#[uniffi::export]
pub fn composer_trigger(text: String, cursor: u32) -> Option<ComposerTrigger> {
    // Every character with its place, up to the cursor.
    let mut at = 0u32;
    let mut before: Vec<(u32, char)> = Vec::new();
    for c in text.chars() {
        if at >= cursor {
            break;
        }
        before.push((at, c));
        at += c.len_utf16() as u32;
    }
    let from = before
        .iter()
        .rposition(|(_, c)| c.is_whitespace())
        .map_or(0, |i| i + 1);
    let word: String = before[from..].iter().map(|(_, c)| c).collect();
    let first = word.chars().next()?;
    let kind = ComposerTriggerKind::of(first)?;
    let starts_line = from == 0 || before[from - 1].1 == '\n';
    let query = match kind {
        ComposerTriggerKind::CodeLanguage => {
            let q = word.strip_prefix("```")?;
            if q.contains('`') || !starts_line {
                return None;
            }
            q
        }
        _ => &word[first.len_utf8()..],
    };
    if kind != ComposerTriggerKind::Mention && query.contains(first) {
        return None;
    }
    if kind == ComposerTriggerKind::Slash && !starts_line {
        return None;
    }
    Some(ComposerTrigger {
        kind,
        query: query.into(),
        start: before[from].0,
        end: at,
    })
}

#[uniffi::export]
pub fn composer_trigger_texts(kind: ComposerTriggerKind) -> ComposerTriggerTexts {
    let (title, empty, loading) = match kind {
        ComposerTriggerKind::Mention => (
            "Files and folders",
            "No matching files or folders.",
            "Searching workspace files...",
        ),
        ComposerTriggerKind::Slash => (
            "Commands",
            "No matching command.",
            "Searching workspace skills...",
        ),
        ComposerTriggerKind::Skill => (
            "Skills",
            "No skills found. Try / to browse provider commands.",
            "Searching workspace skills...",
        ),
        ComposerTriggerKind::PullRequest => (
            "Pull requests",
            "No matching pull requests.",
            "Finding pull request...",
        ),
        ComposerTriggerKind::CodeLanguage => ("Search languages", "No matching language.", ""),
    };
    ComposerTriggerTexts {
        title: title.into(),
        empty: empty.into(),
        loading: loading.into(),
    }
}

/// What an empty menu says. `available`: how many pull requests the project has.
#[uniffi::export]
pub fn composer_trigger_message(
    trigger: ComposerTrigger,
    loading: bool,
    loaded: bool,
    available: u32,
) -> String {
    let texts = composer_trigger_texts(trigger.kind);
    if loading && !texts.loading.is_empty() {
        return texts.loading;
    }
    let none = trigger.kind == ComposerTriggerKind::PullRequest && available == 0;
    if none && (loaded || trigger.query.is_empty()) {
        return "Pull requests are not available for this project.".into();
    }
    texts.empty
}

/// The name exactly, its start, its middle, anywhere in the text, its letters in order. `None`:
/// not a match.
fn score(candidate: &str, q: &str) -> Option<i64> {
    if q.is_empty() {
        return Some(0);
    }
    let c = swift::composed(candidate).to_lowercase();
    let name = c
        .rsplit('/')
        .find(|part| !part.is_empty())
        .unwrap_or(c.as_str());
    let less = (c.chars().count() / 10) as i64;
    if name == q {
        return Some(1000);
    }
    if name.starts_with(q) {
        return Some(800 - less);
    }
    if name.contains(q) {
        return Some(600 - less);
    }
    if c.contains(q) {
        return Some(400 - less);
    }
    let mut rest = c.chars();
    q.chars()
        .all(|x| rest.any(|y| y == x))
        .then_some(200 - less)
}

fn ranked(rows: Vec<(ComposerTriggerItem, String)>, query: &str) -> Vec<ComposerTriggerItem> {
    let q = swift::composed(query).to_lowercase();
    let mut found: Vec<_> = rows
        .into_iter()
        .filter_map(|(item, text)| score(&text, &q).map(|s| (s, item)))
        .collect();
    found.sort_by_key(|(s, _)| std::cmp::Reverse(*s));
    found.into_iter().take(MOST).map(|(_, i)| i).collect()
}

fn skill(s: &ComposerCatalogEntry, in_slash_menu: bool) -> (ComposerTriggerItem, String) {
    let source = SkillSource::of(&s.scope);
    let id = format!("skill:{}:{}", s.scope, s.name);
    let item = ComposerTriggerItem {
        title_prefix: if in_slash_menu { "/skill:" } else { "" }.into(),
        source: (!in_slash_menu).then_some(source),
        source_label: if in_slash_menu {
            String::new()
        } else {
            format!("{} Skill", source.label())
        },
        insert: Some(format!("${} ", s.name)),
        instructions: s.path.clone(),
        ..ComposerTriggerItem::new(id, &s.name, &s.description)
    };
    (item, s.name.clone())
}

/// The lines of a menu, best first; in their own order while nothing is typed.
#[uniffi::export]
pub fn composer_trigger_items(
    trigger: ComposerTrigger,
    sources: ComposerSources,
) -> Vec<ComposerTriggerItem> {
    let q = trigger.query.as_str();
    match trigger.kind {
        ComposerTriggerKind::Mention => {
            let rows = sources.paths.iter().map(|p| {
                let trimmed = p.path.trim_end_matches('/');
                let (parent, name) = trimmed.rsplit_once('/').unwrap_or(("", trimmed));
                let folder = p.kind == "directory";
                let id = format!("path:{}:{}", p.kind, p.path);
                let item = ComposerTriggerItem {
                    icon: if folder {
                        ComposerItemIcon::Folder
                    } else {
                        ComposerItemIcon::File
                    },
                    insert: Some(format!("@{}{} ", p.path, if folder { "/" } else { "" })),
                    ..ComposerTriggerItem::new(id, name, parent)
                };
                (item, p.path.clone())
            });
            ranked(rows.collect(), q)
        }
        ComposerTriggerKind::Skill => {
            let rows: Vec<_> = sources
                .catalog
                .skills
                .iter()
                .map(|s| skill(s, false))
                .collect();
            if q.is_empty() {
                by_source(rows.into_iter().map(|(i, _)| i).collect())
            } else {
                ranked(rows, q)
            }
        }
        ComposerTriggerKind::Slash => {
            let own = BUILTINS.iter().map(|(command, name, summary)| {
                let asks = matches!(command, BuiltinCommand::Side | BuiltinCommand::Btw);
                let item = ComposerTriggerItem {
                    insert: asks.then(|| format!("/{name} ")),
                    command: (!asks).then_some(*command),
                    ..ComposerTriggerItem::new(
                        format!("slash:{name}"),
                        &format!("/{name}"),
                        summary,
                    )
                };
                (item, name.to_string())
            });
            let provider = sources.catalog.commands.iter().map(|c| {
                let id = format!("provider-slash-command:{}:{}", c.scope, c.name);
                let item = ComposerTriggerItem {
                    insert: Some(format!("/{} ", c.name)),
                    instructions: c.path.clone(),
                    ..ComposerTriggerItem::new(id, &format!("/{}", c.name), &c.description)
                };
                (item, c.name.clone())
            });
            let skills = sources
                .catalog
                .skills
                .iter()
                .filter(|_| sources.skills_in_slash_menu)
                .map(|s| skill(s, true));
            ranked(own.chain(provider).chain(skills).collect(), q)
        }
        ComposerTriggerKind::PullRequest => {
            let digits = !q.is_empty() && q.chars().all(|c| c.is_ascii_digit());
            let rows = sources
                .pull_requests
                .iter()
                .filter(|p| !digits || p.number.to_string().starts_with(q))
                .map(|p| {
                    let state = if p.is_draft {
                        "draft".into()
                    } else {
                        p.state.to_lowercase()
                    };
                    let title = format!("#{}", p.number);
                    let id = format!("pull-request:{}", p.number);
                    let item = ComposerTriggerItem {
                        icon: ComposerItemIcon::PullRequest { state },
                        insert: Some(format!("#{} ", p.number)),
                        ..ComposerTriggerItem::new(id, &title, &p.title)
                    };
                    (item, format!("{} {}", p.number, p.title))
                });
            ranked(rows.collect(), if digits { "" } else { q })
        }
        ComposerTriggerKind::CodeLanguage => {
            let rows = LANGUAGES.iter().map(|(id, title)| {
                let item = ComposerTriggerItem {
                    insert: Some(format!("```{id}\n")),
                    ..ComposerTriggerItem::new(format!("code-language:{id}"), title, id)
                };
                (item, format!("{title} {id}"))
            });
            ranked(rows.collect(), q)
        }
    }
}

/// Skills by source, with a header on the first of each. The limit is for each source: many
/// personal skills do not hide those of the project.
fn by_source(mut items: Vec<ComposerTriggerItem>) -> Vec<ComposerTriggerItem> {
    let label = |i: &ComposerTriggerItem| i.source.map_or("", SkillSource::label);
    items.sort_by_key(label);
    let (mut last, mut count) = ("", 0);
    items.retain_mut(|i| {
        let l = label(i);
        count = if l == last { count + 1 } else { 1 };
        if count == 1 {
            i.header = Some(l.into());
        }
        last = l;
        count <= MOST
    });
    items
}

/// A text and the place of the cursor in it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerEdit {
    pub text: String,
    pub cursor: u32,
}

/// The text once a line is chosen: the word goes, `insert` takes its place, without a second
/// blank when one follows. Without `insert` (a command that runs) a blank text is emptied.
#[uniffi::export]
pub fn apply_composer_trigger(
    text: String,
    trigger: ComposerTrigger,
    insert: Option<String>,
) -> ComposerEdit {
    let units: Vec<u16> = text.encode_utf16().collect();
    let end = (trigger.end as usize).min(units.len());
    let start = (trigger.start as usize).min(end);
    let head = String::from_utf16_lossy(&units[..start]);
    let tail = String::from_utf16_lossy(&units[end..]);
    let Some(mut put) = insert else {
        let rest = head.clone() + &tail;
        let blank = swift::trim(&rest).is_empty();
        return ComposerEdit {
            text: if blank { String::new() } else { rest },
            cursor: if blank { 0 } else { start as u32 },
        };
    };
    if put.ends_with(' ') && tail.starts_with(char::is_whitespace) {
        put.pop();
    }
    let cursor = start + put.encode_utf16().count();
    ComposerEdit {
        text: head + &put + &tail,
        cursor: cursor as u32,
    }
}

/// Reads a message that is sent: one of the app's own commands, or `None`.
#[uniffi::export]
pub fn typed_command(text: String) -> Option<TypedCommand> {
    let t = swift::trim(&text);
    let head = t.split(char::is_whitespace).next()?;
    let name = head.strip_prefix('/')?.to_lowercase();
    let (command, ..) = BUILTINS.iter().find(|(_, n, _)| *n == name)?;
    Some(TypedCommand {
        command: *command,
        argument: swift::trim(&t[head.len()..]).into(),
    })
}

const LANGUAGES: [(&str, &str); 31] = [
    ("text", "Plain text"),
    ("bash", "Bash"),
    ("c", "C"),
    ("cpp", "C++"),
    ("csharp", "C#"),
    ("css", "CSS"),
    ("diff", "Diff"),
    ("dockerfile", "Dockerfile"),
    ("go", "Go"),
    ("html", "HTML"),
    ("java", "Java"),
    ("javascript", "JavaScript"),
    ("json", "JSON"),
    ("jsx", "JSX"),
    ("kotlin", "Kotlin"),
    ("markdown", "Markdown"),
    ("objective-c", "Objective-C"),
    ("php", "PHP"),
    ("python", "Python"),
    ("ruby", "Ruby"),
    ("rust", "Rust"),
    ("scss", "SCSS"),
    ("shell", "Shell"),
    ("sql", "SQL"),
    ("swift", "Swift"),
    ("toml", "TOML"),
    ("tsx", "TSX"),
    ("typescript", "TypeScript"),
    ("xml", "XML"),
    ("yaml", "YAML"),
    ("zsh", "Zsh"),
];

#[cfg(test)]
mod tests {
    use super::*;
    use ComposerTriggerKind::*;

    fn at_end(text: &str) -> Option<ComposerTrigger> {
        composer_trigger(text.into(), text.encode_utf16().count() as u32)
    }
    fn found(text: &str) -> Option<(ComposerTriggerKind, String)> {
        at_end(text).map(|t| (t.kind, t.query))
    }
    fn titles(text: &str, s: &ComposerSources) -> Vec<String> {
        composer_trigger_items(at_end(text).unwrap(), s.clone())
            .into_iter()
            .map(|i| i.title)
            .collect()
    }
    fn entry(scope: &str, name: &str) -> ComposerCatalogEntry {
        ComposerCatalogEntry {
            name: name.into(),
            description: format!("About {name}"),
            scope: scope.into(),
            path: format!("/{name}.md"),
        }
    }

    #[test]
    fn words_that_open_a_menu() {
        assert_eq!(found("see @src/a"), Some((Mention, "src/a".into())));
        assert_eq!(found("@a@b"), Some((Mention, "a@b".into())));
        assert_eq!(found("/co"), Some((Slash, "co".into())));
        assert_eq!(found("one\n/"), Some((Slash, "".into())));
        assert_eq!(found("a $x"), Some((Skill, "x".into())));
        assert_eq!(found("#12"), Some((PullRequest, "12".into())));
        assert_eq!(found("x\n```ru"), Some((CodeLanguage, "ru".into())));
        for no in [
            "", "a", "a /b", "/usr/bin", "##", "$$", "``", "a ```x", "```a`", "@a ",
        ] {
            assert_eq!(found(no), None, "{no}");
        }
        // The cursor is in the middle, after an emoji of two units.
        let t = composer_trigger("\u{1F600} @ab cd".into(), 6).unwrap();
        assert_eq!((t.query.as_str(), t.start, t.end), ("ab", 3, 6));
    }

    #[test]
    fn ranking() {
        let s = |c: &str, q: &str| score(c, q);
        assert_eq!(s("src/Main.rs", "main.rs"), Some(1000));
        assert_eq!(s("src/Main.rs", "main"), Some(799));
        assert_eq!(s("src/Main.rs", "ain"), Some(599));
        assert_eq!(s("src/Main.rs", "src/"), Some(399));
        assert_eq!(s("src/Main.rs", "smr"), Some(199));
        assert_eq!(s("src/Main.rs", "zz"), None);
    }

    #[test]
    fn commands_and_skills() {
        let mut s = ComposerSources {
            catalog: ComposerCatalog {
                skills: vec![
                    entry("project", "deploy"),
                    entry("app", "notes"),
                    entry("project", "audit"),
                ],
                commands: vec![entry("personal", "review")],
            },
            skills_in_slash_menu: true,
            ..Default::default()
        };
        assert_eq!(titles("/", &s).len(), 11);
        assert_eq!(titles("/c", &s), ["/clear", "/compact"]);
        s.skills_in_slash_menu = false;
        assert_eq!(titles("/", &s).last().unwrap(), "/review");
        let skills = composer_trigger_items(at_end("$").unwrap(), s.clone());
        let heads: Vec<_> = skills.iter().map(|i| i.header.as_deref()).collect();
        assert_eq!(heads, [Some("App"), Some("Project"), None]);
        assert_eq!(skills[1].source_label, "Project Skill");
        assert_eq!(skills[1].insert.as_deref(), Some("$deploy "));
        let side = &composer_trigger_items(at_end("/side").unwrap(), s.clone())[0];
        assert_eq!(
            (side.insert.as_deref(), side.command),
            (Some("/side "), None)
        );
        let fork = &composer_trigger_items(at_end("/fork").unwrap(), s)[0];
        assert_eq!(
            (fork.insert.as_deref(), fork.command),
            (None, Some(BuiltinCommand::Fork))
        );
    }

    #[test]
    fn pull_requests_and_files() {
        let s = ComposerSources {
            paths: vec![
                ProjectPathEntry {
                    path: "src/ui".into(),
                    kind: "directory".into(),
                },
                ProjectPathEntry {
                    path: "readme.md".into(),
                    kind: "file".into(),
                },
            ],
            pull_requests: composer_pull_requests(
                r#"[{"number":12,"title":"Fix 3 bugs","state":"OPEN"},{"number":31,"title":"Docs","state":"open","is_draft":true}]"#.into(),
            ),
            ..Default::default()
        };
        assert_eq!(titles("#3", &s), ["#31"]);
        assert_eq!(titles("#fix", &s), ["#12"]);
        let pr = &composer_trigger_items(at_end("#").unwrap(), s.clone())[1];
        assert_eq!(
            pr.icon,
            ComposerItemIcon::PullRequest {
                state: "draft".into()
            }
        );
        let files = composer_trigger_items(at_end("@").unwrap(), s);
        assert_eq!(
            (files[0].title.as_str(), files[0].subtitle.as_str()),
            ("ui", "src")
        );
        assert_eq!(files[0].insert.as_deref(), Some("@src/ui/ "));
        let none = at_end("#").unwrap();
        assert!(
            composer_trigger_message(none.clone(), false, false, 0).starts_with("Pull requests")
        );
        assert_eq!(
            composer_trigger_message(none, true, false, 0),
            "Finding pull request..."
        );
    }

    #[test]
    fn choosing_a_line() {
        let put = |text: &str, cursor: u32, insert: Option<&str>| {
            let t = composer_trigger(text.into(), cursor).unwrap();
            let e = apply_composer_trigger(text.into(), t, insert.map(Into::into));
            (e.text, e.cursor)
        };
        assert_eq!(put("a @b", 4, Some("@bc ")), ("a @bc ".into(), 6));
        assert_eq!(put("a @b c", 4, Some("@bc ")), ("a @bc c".into(), 5));
        assert_eq!(put("/clear", 6, None), (String::new(), 0));
        assert_eq!(put("hey\n/fork", 9, None), ("hey\n".into(), 4));
        assert_eq!(
            typed_command(" /SIDE why so? ".into()),
            Some(TypedCommand {
                command: BuiltinCommand::Side,
                argument: "why so?".into()
            })
        );
        assert_eq!(typed_command("/echo hi".into()), None);
        assert_eq!(typed_command("fork".into()), None);
    }
}
