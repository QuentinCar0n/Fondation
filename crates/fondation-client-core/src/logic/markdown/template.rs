//! Artifact templates (`MarkdownTemplates.swift`):
//! `::artifact-template{artifact_kind=document display_name="Board memo" skill_directory=/abs skill_name=artifact-template-…}`.

use crate::logic::swift_text::{has_prefix, has_suffix, trim};

/// A template card with its texts.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownTemplate {
    pub artifact_kind: String,
    pub display_name: String,
    pub skill_directory: String,
    pub skill_name: String,
    /// "Document template".
    pub kind_label: String,
    /// What "Use template" adds to the draft.
    pub prompt: String,
    /// SF Symbol name.
    pub symbol: String,
}

/// `parseDirective`: known kind, a name, an absolute folder, a skill named `artifact-template-…`.
pub(crate) fn parse_directive(line: &str) -> Option<MarkdownTemplate> {
    if !has_prefix(line, "::") || !has_suffix(line, "}") {
        return None;
    }
    let body = &line[line.find('{')? + 1..line.len() - 1];
    let attrs = attributes(body);
    // The last value of a repeated key counts.
    let get = |key: &str| attrs.iter().rev().find(|(k, _)| *k == key).map(|(_, v)| *v);
    let kind = get("artifact_kind")?;
    let (kind_label, start, symbol) = kind_texts(kind)?;
    let name = trim(get("display_name")?);
    let directory = get("skill_directory").filter(|d| is_absolute(d))?;
    let skill = get("skill_name").filter(|s| s.starts_with("artifact-template-"))?;
    if name.is_empty() {
        return None;
    }
    let prompt = match kind {
        "presentation" => format!("{start} the ${skill} template about…"),
        "image" => format!("{start} this ${skill} of…"),
        _ => format!("{start} this ${skill} about…"),
    };
    Some(MarkdownTemplate {
        artifact_kind: kind.into(),
        display_name: name.into(),
        skill_directory: directory.into(),
        skill_name: skill.into(),
        kind_label: kind_label.into(),
        prompt,
        symbol: symbol.into(),
    })
}

/// Label, start of the prompt, symbol.
fn kind_texts(kind: &str) -> Option<(&'static str, &'static str, &'static str)> {
    Some(match kind {
        "document" => ("Document template", "Create a document using", "doc.text"),
        "presentation" => (
            "Presentation template",
            "Create a presentation using",
            "rectangle.on.rectangle",
        ),
        "spreadsheet" => (
            "Spreadsheet template",
            "Create a spreadsheet using",
            "tablecells",
        ),
        "site" => ("Site template", "Create a Site using", "globe"),
        "google-docs" => (
            "Google Doc template",
            "Create a Google Doc using",
            "doc.text",
        ),
        "google-slides" => (
            "Google Slides template",
            "Create a Google Slides presentation using",
            "rectangle.on.rectangle",
        ),
        "google-sheets" => (
            "Google Sheet template",
            "Create a Google Sheet using",
            "tablecells",
        ),
        "image" => ("Image template", "Create an image using", "photo"),
        "email" => ("Email template", "Draft an email using", "envelope"),
        "slack" => ("Slack template", "Draft a Slack message using", "number"),
        _ => return None,
    })
}

fn is_absolute(path: &str) -> bool {
    let b = path.as_bytes();
    let drive = b.len() >= 3 && b[0].is_ascii_alphabetic() && b[1] == b':';
    path.starts_with('/') && !path.starts_with("//") || drive && matches!(b[2], b'\\' | b'/')
}

/// `key=value key="quoted value"`; a key without `=` is skipped.
fn attributes(body: &str) -> Vec<(&str, &str)> {
    let mut out = Vec::new();
    let mut rest = body.trim_start();
    while !rest.is_empty() {
        let end = rest.find(|c: char| c == '=' || c.is_whitespace());
        let (key, after) = rest.split_at(end.unwrap_or(rest.len()));
        let Some(after) = after.strip_prefix('=') else {
            rest = after.trim_start();
            continue;
        };
        let value;
        if let Some(quoted) = after.strip_prefix('"') {
            (value, rest) = quoted.split_once('"').unwrap_or((quoted, ""));
        } else {
            let end = after.find(char::is_whitespace).unwrap_or(after.len());
            (value, rest) = after.split_at(end);
        }
        out.push((key, value));
        rest = rest.trim_start();
    }
    out
}

/// `ArtifactTemplate.append`: the draft with the prompt of a template at its end, unless it ends
/// with it already.
#[uniffi::export]
pub fn markdown_template_append(prompt: String, draft: String) -> String {
    if let Some(before) = draft.trim_end().strip_suffix(prompt.as_str())
        && (before.is_empty() || before.ends_with(char::is_whitespace))
    {
        return draft;
    }
    let space = !draft.is_empty() && !draft.ends_with(char::is_whitespace);
    format!("{draft}{}{prompt}", if space { " " } else { "" })
}
