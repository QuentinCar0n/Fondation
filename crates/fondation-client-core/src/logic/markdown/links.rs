//! What a link of a reply is and may do (`isAllowedLink`, `MarkdownThreadB2Links.swift`,
//! `MarkdownModelReferences.swift`, `MarkdownLinkActions.swift`). The text comes from an agent: a
//! link must not sign in an account nor start another app.

use crate::logic::percent::{decode_or_raw, encode, query_value};
use crate::logic::swift_text::path_extension;

/// A skill of the catalog of the composer.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownSkill {
    pub name: String,
    /// Instructions file, empty when there is none.
    pub path: String,
}

/// A model a provider of the daemon offers.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownModel {
    pub instance_id: String,
    pub provider_label: String,
    pub model_id: String,
    pub label: String,
}

/// What a tap on the link does.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownLinkTarget {
    /// Open in the file viewer of the app.
    File {
        path: String,
    },
    /// Open in the system browser. `loopback`: an address of the machine itself.
    Web {
        loopback: bool,
    },
    Mail,
    /// Open the thread in the app.
    Thread {
        thread_id: String,
    },
    /// Open the instructions of the skill, when it has a file.
    Skill {
        name: String,
        instructions_path: Option<String>,
    },
    /// Show the label, then the provider and the source.
    Model {
        source: String,
        label: String,
        provider_label: String,
    },
    /// Does nothing.
    Refused,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownLink {
    pub url: String,
    pub target: MarkdownLinkTarget,
}

/// Names the text can refer to.
#[derive(Debug, Clone, Default)]
pub(crate) struct Names {
    /// Longest name first.
    pub skills: Vec<MarkdownSkill>,
    pub models: Vec<MarkdownModel>,
}

impl Names {
    pub fn new(mut skills: Vec<MarkdownSkill>, models: Vec<MarkdownModel>) -> Self {
        skills.retain(|s| !s.name.is_empty());
        skills.sort_by_key(|s| std::cmp::Reverse(s.name.chars().count()));
        Self { skills, models }
    }

    /// `instructionsPath`: a local path, never a URL.
    fn instructions(&self, name: &str) -> Option<String> {
        let path = &self.skills.iter().find(|s| s.name == name)?.path;
        let is_url = path.split_once("://").is_some_and(|(s, _)| is_scheme(s));
        (!path.is_empty() && !is_url).then(|| path.clone())
    }
}

const SKILL: &str = "fondation-skill";
const MODEL: &str = "fondation-model";

/// The parts of an address Foundation's `URL` gives.
struct Url<'a> {
    scheme: Option<&'a str>,
    host: Option<&'a str>,
    path: &'a str,
}

fn is_scheme(s: &str) -> bool {
    s.starts_with(|c: char| c.is_ascii_alphabetic())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

fn split_url(url: &str) -> Url<'_> {
    let (scheme, rest) = match url.split_once(':') {
        Some((s, rest)) if is_scheme(s) => (Some(s), rest),
        _ => (None, url),
    };
    let rest = &rest[..rest.find(['?', '#']).unwrap_or(rest.len())];
    let Some(authority) = rest.strip_prefix("//") else {
        return Url {
            scheme,
            host: None,
            path: rest,
        };
    };
    let (authority, path) = authority.split_at(authority.find('/').unwrap_or(authority.len()));
    let host = authority.rsplit('@').next().unwrap_or(authority);
    let host = match host.strip_prefix('[') {
        Some(v6) => v6.split(']').next().unwrap_or(v6),
        None => host.split(':').next().unwrap_or(host),
    };
    Url {
        scheme,
        host: Some(host),
        path,
    }
}

/// The host as it is written, for a text the user typed.
pub(crate) fn written_host(url: &str) -> Option<&str> {
    split_url(url).host
}

/// Host of an address (`URL.host`). Of a web address, the one a connection goes to:
/// `https://evil.example\@studio.local/` is evil.example.
pub(crate) fn url_host(url: &str) -> Option<String> {
    let parts = split_url(url);
    let web = |s: &str| ["http", "https", "ws", "wss"].contains(&s.to_ascii_lowercase().as_str());
    if parts.scheme.is_some_and(web) {
        let host = reqwest::Url::parse(url).ok()?.host_str()?.to_string();
        return Some(host.trim_matches(['[', ']']).into());
    }
    parts.host.map(Into::into)
}

/// `filePath(for:)`: a `file:` address or an address without a scheme.
fn file_path(url: &str) -> Option<String> {
    let parts = split_url(url);
    match parts.scheme {
        Some(s) if s.eq_ignore_ascii_case("file") => Some(decode_or_raw(parts.path)),
        Some(_) => None,
        None => {
            let path = decode_or_raw(url);
            (!path.is_empty() && !path.starts_with('#')).then_some(path)
        }
    }
}

/// The target of a link address.
pub(crate) fn target(url: &str, names: &Names) -> MarkdownLinkTarget {
    if let Some(path) = file_path(url) {
        return MarkdownLinkTarget::File { path };
    }
    let parts = split_url(url);
    let scheme = parts.scheme.unwrap_or("");
    match scheme.to_ascii_lowercase().as_str() {
        "http" | "https" => match parts.host {
            Some(host) if !host.is_empty() => MarkdownLinkTarget::Web {
                loopback: is_loopback(host),
            },
            _ => MarkdownLinkTarget::Refused,
        },
        "mailto" => MarkdownLinkTarget::Mail,
        "fondation" => {
            // Only threads: never `fondation://auth`, `pair` or `share`.
            let id = parts.path.split('/').find(|p| !p.is_empty());
            match id {
                Some(id) if scheme == "fondation" && parts.host == Some("thread") => {
                    MarkdownLinkTarget::Thread {
                        thread_id: decode_or_raw(id),
                    }
                }
                _ => MarkdownLinkTarget::Refused,
            }
        }
        SKILL => {
            let name = decode_or_raw(parts.path);
            MarkdownLinkTarget::Skill {
                instructions_path: names.instructions(&name),
                name,
            }
        }
        MODEL => {
            let source = query_value(url, "s").unwrap_or_default();
            resolve_model(&source, names).unwrap_or(MarkdownLinkTarget::Refused)
        }
        _ => MarkdownLinkTarget::Refused,
    }
}

fn is_loopback(host: &str) -> bool {
    let host = host.to_ascii_lowercase();
    matches!(host.as_str(), "localhost" | "127.0.0.1" | "0.0.0.0" | "::1")
        || host.ends_with(".localhost")
}

/// `MarkdownModelReferences.resolve`.
pub(crate) fn resolve_model(source: &str, names: &Names) -> Option<MarkdownLinkTarget> {
    let (instance, model) = source.strip_prefix("model:")?.split_once('/')?;
    if instance.is_empty() || model.is_empty() {
        return None;
    }
    let of_provider = || names.models.iter().filter(|m| m.instance_id == instance);
    let known = of_provider().find(|m| m.model_id == model);
    Some(MarkdownLinkTarget::Model {
        source: source.into(),
        label: known.map_or(model, |m| &m.label).into(),
        provider_label: of_provider()
            .next()
            .map_or(instance, |m| &m.provider_label)
            .into(),
    })
}

/// Address of a model reference inside the text.
pub(crate) fn model_url(source: &str) -> String {
    format!("{MODEL}://ref?s={}", encode(source, "-._~:/"))
}

pub(crate) fn skill_url(name: &str) -> String {
    format!("{SKILL}:{}", encode(name, "-._~:"))
}

/// `model:<instance>/<model>` tokens of a text, as byte ranges.
pub(crate) fn model_mentions(text: &str) -> Vec<(usize, usize)> {
    let is_id = |c: char| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-');
    let run = |from: usize, ok: &dyn Fn(char) -> bool| {
        text[from..].len() - text[from..].trim_start_matches(ok).len()
    };
    let mut out = Vec::new();
    let mut from = 0;
    while let Some(at) = text[from..].find("model:") {
        let start = from + at;
        from = start + "model:".len();
        let before = text[..start].chars().next_back();
        if before.is_some_and(|c| c == '/' || c == '_' || c.is_alphanumeric()) {
            continue;
        }
        let instance = run(from, &is_id);
        let slash = from + instance;
        if instance == 0 || !text[slash..].starts_with('/') {
            continue;
        }
        let model = run(slash + 1, &|c| is_id(c) || c == ':');
        let token = &text[..slash + 1 + model];
        // The last character is a letter, a digit or `_`: a full stop ends the sentence.
        let end = token.trim_end_matches(['.', ':', '-']).len();
        if end > slash + 1 {
            out.push((start, end));
            from = end;
        }
    }
    out
}

/// `$name` of the known skills, as byte ranges with the name.
pub(crate) fn skill_mentions<'a>(text: &str, names: &'a Names) -> Vec<(usize, usize, &'a str)> {
    if names.skills.is_empty() {
        return Vec::new();
    }
    let is_word = |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-');
    let mut out: Vec<(usize, usize, &str)> = Vec::new();
    for (start, _) in text.match_indices('$') {
        let before = text[..start].chars().next_back();
        let overlaps = out.last().is_some_and(|(_, end, _)| start < *end);
        if overlaps || before.is_some_and(|c| c == '$' || is_word(c)) {
            continue;
        }
        let rest = &text[start + 1..];
        let known = names.skills.iter().map(|s| s.name.as_str()).find(|n| {
            let after = rest.strip_prefix(n);
            after.is_some_and(|after| !after.starts_with(is_word))
        });
        if let Some(name) = known {
            out.push((start, start + 1 + name.len(), name));
        }
    }
    out
}

/// One entry of the menu of a link.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownMenuItem {
    pub title: String,
    pub action: MarkdownMenuAction,
    pub enabled: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownMenuAction {
    PreviewMedia,
    Open,
    OpenDiff,
    OpenInBrowser,
    Reveal,
    Download,
    CopyRelativePath,
    CopyFullPath,
    CopyUrl,
    OpenInFileViewer,
    SaveMedia,
    CopyImage,
    ShareUrl,
    ViewInstructions,
    /// Copies `$name`.
    CopySkill,
    OpenThread,
    CopyModel,
    ShareModel,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownLinkMenu {
    pub title: String,
    pub items: Vec<MarkdownMenuItem>,
}

fn item(title: &str, action: MarkdownMenuAction) -> MarkdownMenuItem {
    MarkdownMenuItem {
        title: title.into(),
        action,
        enabled: true,
    }
}

/// Menu of a long press on a link (iPhone). `thread_title` is the title of the thread the link
/// opens, when the app knows it.
#[uniffi::export]
pub fn markdown_link_menu(link: MarkdownLink, thread_title: Option<String>) -> MarkdownLinkMenu {
    use MarkdownMenuAction as A;
    let (title, items) = match link.target {
        MarkdownLinkTarget::Model { source, label, .. } => (
            if label.is_empty() { source } else { label },
            vec![
                item("Copy model reference", A::CopyModel),
                item("Share model reference", A::ShareModel),
            ],
        ),
        MarkdownLinkTarget::Skill {
            name,
            instructions_path,
        } => {
            let view = MarkdownMenuItem {
                enabled: instructions_path.is_some(),
                ..item("View instructions", A::ViewInstructions)
            };
            (name, vec![view, item("Copy skill", A::CopySkill)])
        }
        MarkdownLinkTarget::Thread { .. } => (
            thread_title
                .filter(|t| !t.is_empty())
                .unwrap_or_else(|| "Thread".into()),
            vec![
                item("Open thread", A::OpenThread),
                item("Copy link", A::CopyUrl),
            ],
        ),
        MarkdownLinkTarget::Web { loopback: true } => (
            link.url,
            vec![
                item("Open on this device", A::Open),
                item("Copy link", A::CopyUrl),
            ],
        ),
        MarkdownLinkTarget::File { path } => {
            let items = mobile_file_menu(&path);
            (path, items)
        }
        target => {
            let open = MarkdownMenuItem {
                enabled: target != MarkdownLinkTarget::Refused,
                ..item("Open link", A::Open)
            };
            let items = vec![
                open,
                item("Copy link", A::CopyUrl),
                item("Share link", A::ShareUrl),
            ];
            (link.url, items)
        }
    };
    MarkdownLinkMenu { title, items }
}

/// Extension of a cited path, without its `#L12`.
fn extension(path: &str) -> String {
    let clean = path.split('#').find(|p| !p.is_empty()).unwrap_or(path);
    path_extension(clean).to_lowercase()
}

fn is_media(path: &str) -> bool {
    is_video(path)
        || matches!(
            extension(path).as_str(),
            "png" | "jpg" | "jpeg" | "gif" | "webp" | "heic" | "bmp" | "tiff" | "svg"
        )
}

fn is_video(path: &str) -> bool {
    matches!(extension(path).as_str(), "mp4" | "mov" | "m4v" | "webm")
}

/// `mobileFileMenu`.
fn mobile_file_menu(path: &str) -> Vec<MarkdownMenuItem> {
    use MarkdownMenuAction as A;
    let mut items = vec![
        item("Copy full path", A::CopyFullPath),
        item("Copy relative path", A::CopyRelativePath),
        item("Open in file viewer", A::OpenInFileViewer),
    ];
    if is_media(path) {
        let save = if is_video(path) {
            "Save video"
        } else {
            "Save image"
        };
        items.push(item(save, A::SaveMedia));
        items.push(item("Share", A::Download));
    } else {
        items.push(item("Save or share", A::Download));
    }
    items
}

/// Context menu of a file link on the Mac (`FileLinkCommands.fileMenu`), titled
/// "File options for <path>".
#[uniffi::export]
pub fn markdown_file_menu(path: String) -> MarkdownLinkMenu {
    use MarkdownMenuAction as A;
    let mut items = Vec::new();
    if is_media(&path) {
        items.push(item("Preview media", A::PreviewMedia));
    }
    items.push(item("Open", A::Open));
    items.push(item("Open diff", A::OpenDiff));
    if matches!(extension(&path).as_str(), "html" | "htm" | "svg" | "pdf") {
        items.push(item("Open in integrated browser", A::OpenInBrowser));
    }
    items.extend([
        item("Reveal in Finder", A::Reveal),
        item("Download", A::Download),
        item("Copy relative path", A::CopyRelativePath),
        item("Copy full path", A::CopyFullPath),
    ]);
    MarkdownLinkMenu {
        title: format!("File options for {path}"),
        items,
    }
}

/// `FileLinkCommands.mediaMenu`: menu of an image or video of a reply.
#[uniffi::export]
pub fn markdown_media_menu(is_file: bool, is_video: bool) -> Vec<MarkdownMenuItem> {
    use MarkdownMenuAction as A;
    let mut items = if is_file {
        vec![
            item("Copy full path", A::CopyFullPath),
            item("Copy relative path", A::CopyRelativePath),
            item("Open in file viewer", A::OpenInFileViewer),
        ]
    } else {
        vec![item("Copy URL", A::CopyUrl)]
    };
    if is_video {
        items.push(item("Save video", A::SaveMedia));
    } else {
        items.push(item("Save image", A::SaveMedia));
        items.push(item("Copy image", A::CopyImage));
    }
    items
}
