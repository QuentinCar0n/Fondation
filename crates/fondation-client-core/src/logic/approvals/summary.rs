//! What an approval asks, in plain words, and the risk it runs (`ApprovalSummary.swift`).

use std::sync::LazyLock;

use regex::{Regex, RegexBuilder};

use super::windows_risk;
use crate::logic::swift;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ApprovalKind {
    Command,
    FileEdit,
    FileRead,
    Other,
}

/// The only amber line of an open card.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ApprovalRisk {
    /// Deletes, overwrites or force-pushes.
    Destructive,
    /// Touches system folders or credentials.
    OutsideWorkspace,
}

#[uniffi::export]
pub fn approval_risk_label(risk: ApprovalRisk) -> String {
    match risk {
        ApprovalRisk::Destructive => "Can't be undone",
        ApprovalRisk::OutsideWorkspace => "Outside the project folder",
    }
    .into()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovalSummary {
    pub kind: ApprovalKind,
    /// `Run a command`, `Edit 3 files`, or the request's own title.
    pub headline: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// The title, when it says more than the headline.
    pub subtitle: Option<String>,
    pub risk: Option<ApprovalRisk>,
}

fn clean(s: Option<&str>) -> Option<&str> {
    s.map(swift::trim).filter(|t| !t.is_empty())
}

fn has(text: &str, words: &[&str]) -> bool {
    words.iter().any(|w| text.contains(w))
}

/// Every line is a path: no space, and a slash or a period.
fn looks_like_paths(text: &str) -> bool {
    swift::lines(text).all(|line| {
        let s = swift::trim_spaces(line);
        !s.contains(' ') && s.contains(['/', '.'])
    })
}

fn kind(title: &str, command: Option<&str>, path: Option<&str>) -> ApprovalKind {
    let t = title.to_lowercase();
    let reads = has(&t, &["read", "lire", "lecture", "view file", "open file"]);
    let edits = has(
        &t,
        &[
            "file", "fichier", "edit", "write", "patch", "modif", "apply", "create",
        ],
    );
    if path.is_some() {
        return if reads && !t.contains("write") {
            ApprovalKind::FileRead
        } else {
            ApprovalKind::FileEdit
        };
    }
    if let Some(c) = command {
        return if reads && t.contains("file") {
            ApprovalKind::FileRead
        } else if edits && !has(&t, &["command", "shell"]) && looks_like_paths(c) {
            ApprovalKind::FileEdit
        } else {
            ApprovalKind::Command
        };
    }
    if reads {
        ApprovalKind::FileRead
    } else if edits {
        ApprovalKind::FileEdit
    } else {
        ApprovalKind::Other
    }
}

/// A short title that only repeats the kind.
fn is_generic(title: &str, kind: ApprovalKind) -> bool {
    let words: &[&str] = match kind {
        ApprovalKind::Command => &["command", "shell", "bash", "exec", "run", "terminal"],
        ApprovalKind::FileEdit => &[
            "file", "fichier", "edit", "write", "patch", "modif", "apply", "change",
        ],
        ApprovalKind::FileRead => &["read", "lire", "lecture", "file", "fichier"],
        ApprovalKind::Other => &[],
    };
    swift::count(title) <= 32 && has(&title.to_lowercase(), words)
}

/// The patterns of the Swift apps, as they are: a safety rule is the same everywhere. The flag
/// tells the ones where case counts.
const DESTRUCTIVE: [(&str, bool); 13] = [
    (
        r"(^|[\s;&|(])rm\s+(-[a-z]*[rf][a-z]*\s|--recursive|--force)",
        false,
    ),
    (
        r"git\s+push\b[^\n;&|]*(\s--force\b|\s-f\b|\s--force-with-lease\b|\s\+)",
        false,
    ),
    (r"git\s+reset\s+--hard", false),
    (r"git\s+clean\s+-[a-z]*f", false),
    (r"git\s+branch\s+-D\b", true),
    (r"git\s+checkout\s+--\s", false),
    (r"(^|[\s;&|(])sudo\s", false),
    (r"(^|[\s;&|(])mkfs", false),
    (r"(^|[\s;&|(])dd\s+[^\n]*of=", false),
    (r"\b(drop|truncate)\s+(table|database|schema)\b", false),
    (r"(^|[\s;&|(])(chmod|chown)\s+-R\b", false),
    (r"(^|[\s;&|(])(shred|wipefs)\s", false),
    (r">\s*/dev/(sd|disk|nvme)", false),
];
const OUTSIDE: [&str; 3] = [
    r#"(^|[\s'"=:>])/(etc|usr|bin|sbin|System|Library|private|var|opt|boot|dev)/"#,
    r#"(^|[\s'"=:>])~/\.(ssh|aws|gnupg|config|kube|docker|netrc|npmrc)"#,
    r#"(^|[\s'"=:>])~/Library/"#,
];

fn regex(pattern: &str, case_counts: bool) -> Regex {
    RegexBuilder::new(pattern)
        .case_insensitive(!case_counts)
        .build()
        .expect("a pattern of this file")
}

static DESTRUCTIVE_RULES: LazyLock<Vec<Regex>> =
    LazyLock::new(|| DESTRUCTIVE.iter().map(|(p, c)| regex(p, *c)).collect());
static OUTSIDE_RULES: LazyLock<Vec<Regex>> =
    LazyLock::new(|| OUTSIDE.iter().map(|p| regex(p, true)).collect());

/// Destructive wins over outside the project. The Unix and the Windows lists are both read.
#[uniffi::export]
pub fn approval_risk(command: Option<String>, path: Option<String>) -> Option<ApprovalRisk> {
    let text = [command, path]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join("\n");
    if DESTRUCTIVE_RULES.iter().any(|r| r.is_match(&text)) || windows_risk::is_destructive(&text) {
        Some(ApprovalRisk::Destructive)
    } else if OUTSIDE_RULES.iter().any(|r| r.is_match(&text)) || windows_risk::is_outside(&text) {
        Some(ApprovalRisk::OutsideWorkspace)
    } else {
        None
    }
}

#[uniffi::export]
pub fn approval_summary(
    title: Option<String>,
    command: Option<String>,
    path: Option<String>,
) -> ApprovalSummary {
    let title = clean(title.as_deref());
    let command = clean(command.as_deref());
    let path = clean(path.as_deref());
    let kind = kind(title.unwrap_or_default(), command, path);
    let files = |one: &str, verb: &str| {
        let n = path.or(command).map_or(0, |t| {
            swift::lines(t)
                .filter(|l| !swift::trim_spaces(l).is_empty())
                .count()
        });
        if n > 1 {
            format!("{verb} {n} files")
        } else {
            one.to_string()
        }
    };
    let (headline, symbol) = match kind {
        ApprovalKind::Command => ("Run a command".into(), "terminal"),
        ApprovalKind::FileEdit => (files("Edit a file", "Edit"), "square.and.pencil"),
        ApprovalKind::FileRead => (files("Read a file", "Read"), "doc.text.magnifyingglass"),
        ApprovalKind::Other => (
            title.unwrap_or("Allow an action").into(),
            "wrench.and.screwdriver",
        ),
    };
    ApprovalSummary {
        kind,
        headline,
        symbol: symbol.into(),
        subtitle: title
            .filter(|t| {
                kind != ApprovalKind::Other
                    && Some(*t) != command
                    && Some(*t) != path
                    && !is_generic(t, kind)
            })
            .map(Into::into),
        risk: approval_risk(command.map(Into::into), path.map(Into::into)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ApprovalKind::*;

    fn of(title: &str, command: Option<&str>, path: Option<&str>) -> ApprovalSummary {
        approval_summary(
            Some(title.into()),
            command.map(Into::into),
            path.map(Into::into),
        )
    }

    #[test]
    fn command_reads_as_run_a_command() {
        let s = of(
            "Exécuter la commande shell",
            Some("git push origin main"),
            None,
        );
        assert_eq!(
            (s.kind, s.headline.as_str(), s.symbol.as_str()),
            (Command, "Run a command", "terminal")
        );
        assert_eq!((s.subtitle, s.risk), (None, None));
    }

    #[test]
    fn informative_title_stays_as_subtitle() {
        let title = "Run the unit tests to check the parser fix";
        let s = of(title, Some("python3 -m unittest"), None);
        assert_eq!(
            (s.headline.as_str(), s.subtitle.as_deref()),
            ("Run a command", Some(title))
        );
        assert_eq!(of("ls", Some("ls"), None).subtitle, None);
    }

    #[test]
    fn files_are_counted() {
        let check = |s: ApprovalSummary, kind, headline: &str| {
            assert_eq!((s.kind, s.headline.as_str()), (kind, headline));
        };
        check(
            of("Apply patch", None, Some("src/main.rs")),
            FileEdit,
            "Edit a file",
        );
        let three = of("Edit files", None, Some("a.swift\nb.swift\n\nc.swift"));
        assert_eq!(three.subtitle, None);
        check(three, FileEdit, "Edit 3 files");
        check(
            of("Read file", None, Some("README.md")),
            FileRead,
            "Read a file",
        );
        check(
            of("File change", Some("a.txt\nb.txt"), None),
            FileEdit,
            "Edit 2 files",
        );
        check(
            of("File change", Some("make all"), None),
            Command,
            "Run a command",
        );
    }

    #[test]
    fn other_keeps_the_title() {
        let s = of("Use the browser", None, None);
        assert_eq!(
            (s.kind, s.headline.as_str(), s.subtitle),
            (Other, "Use the browser", None)
        );
        assert_eq!(of("  ", None, None).headline, "Allow an action");
    }

    fn risk(command: &str) -> Option<ApprovalRisk> {
        approval_risk(Some(command.into()), None)
    }

    #[test]
    fn destructive_commands() {
        for c in [
            "rm -rf build",
            "rm -r ./tmp",
            "cd x && rm -f a.txt",
            "git push --force origin main",
            "git push -f",
            "git push origin +main",
            "git reset --hard HEAD~1",
            "git clean -fdx",
            "git branch -D feature",
            "sudo make install",
            "dd if=/dev/zero of=/dev/disk2",
            "psql -c 'DROP TABLE users'",
            "chmod -R 777 .",
            "git checkout -- src",
            "shred -u key",
            "echo x > /dev/disk2",
            "mkfs.ext4 /dev/sda1",
        ] {
            assert_eq!(risk(c), Some(ApprovalRisk::Destructive), "{c}");
        }
        for c in [
            "git push origin main",
            "python3 -m unittest",
            "ls -la",
            "git branch -d merged",
            "npm run format",
            "grep -rn foo src",
        ] {
            assert_eq!(risk(c), None, "{c}");
        }
    }

    #[test]
    fn outside_the_project() {
        let outside = Some(ApprovalRisk::OutsideWorkspace);
        assert_eq!(risk("cat /etc/hosts"), outside);
        assert_eq!(approval_risk(None, Some("~/.ssh/config".into())), outside);
        assert_eq!(risk("cp a.txt ~/Library/Preferences/"), outside);
        assert_eq!(risk("cat src/etc/notes.md"), None);
        assert_eq!(approval_risk(None, None), None);
        assert_eq!(
            risk("sudo rm -rf /usr/local/x"),
            Some(ApprovalRisk::Destructive)
        );
        assert_eq!(
            approval_risk_label(ApprovalRisk::Destructive),
            "Can't be undone"
        );
        assert_eq!(
            approval_risk_label(ApprovalRisk::OutsideWorkspace),
            "Outside the project folder"
        );
    }
}
