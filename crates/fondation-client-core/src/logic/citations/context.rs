//! `ScreensComposerContext.swift`: the context chips of a draft, sent as
//! `[Context: <label>](fondation-context://v1/<id>?d=<base64url json>)`.

use base64::Engine;
use base64::alphabet;
use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};
use serde::{Deserialize, Serialize};

use crate::logic::swift_text::{last_path_component, trim_lines};

const OPEN: &str = "[Context: ";
const HREF: &str = "fondation-context://v1/";
const MIDDLE: &str = "](fondation-context://v1/";

const BASE64: GeneralPurpose = GeneralPurpose::new(
    &alphabet::URL_SAFE,
    GeneralPurposeConfig::new()
        .with_encode_padding(false)
        .with_decode_padding_mode(DecodePaddingMode::Indifferent)
        .with_decode_allow_trailing_bits(true),
);

/// An element of context of a draft: terminal output, review comment, thread, skill, file, machine,
/// page element or annotation, attachment. The JSON keys are the Swift property names.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct ComposerContextRecord {
    pub context_id: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal_label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line_start: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line_end: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub page_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub page_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub comment: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_summary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub style_changes: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selector: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub html_preview: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub styles: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_location: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skill_description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size_bytes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attachment_hash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub environment_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_number: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_state: Option<String>,
    /// A draft pull request: its state shows "draft".
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_is_draft: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_head: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_base: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_url: Option<String>,
    /// Content of a kind this version does not know, sent back as it is.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub payload: Option<String>,
    /// Set on paste when the source could not give the reference.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unavailable: Option<bool>,
    /// The text for the provider.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
}

/// What a context chip and its sheet need besides the record.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerContextInfo {
    pub label: String,
    /// The text handed to the provider.
    pub prompt_text: String,
    /// A kind this version does not know: "Its payload will be preserved when sent."
    pub unsupported: bool,
    pub is_attachment: bool,
    /// The link that goes into the message.
    pub link: String,
}

/// A context link found in a text.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerContextReference {
    pub context_id: String,
    pub record: Option<ComposerContextRecord>,
    /// "Unavailable context" when the record cannot be read or is marked unavailable.
    pub label: String,
    pub available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerContextReferences {
    pub references: Vec<ComposerContextReference>,
    pub rest: String,
}

/// A record of this kind with a new id (`ctx_` and 12 characters of a UUID).
#[uniffi::export]
pub fn new_composer_context(kind: String) -> ComposerContextRecord {
    let uuid = uuid::Uuid::new_v4().to_string();
    ComposerContextRecord {
        context_id: format!("ctx_{}", &uuid[..12]),
        kind,
        ..Default::default()
    }
}

#[uniffi::export]
pub fn composer_context_info(record: ComposerContextRecord) -> ComposerContextInfo {
    ComposerContextInfo {
        label: record.display_label(),
        prompt_text: record.prompt_text(),
        unsupported: record.is_unsupported(),
        is_attachment: matches!(record.kind.as_str(), "image" | "file")
            && record.attachment_hash.is_some(),
        link: record.link(),
    }
}

/// The context links of a text and the rest of the text, trimmed. A text without one comes back as
/// it is.
#[uniffi::export]
pub fn collect_composer_contexts(text: String) -> ComposerContextReferences {
    let (references, rest) = collect(&text);
    ComposerContextReferences { references, rest }
}

pub(crate) fn collect(text: &str) -> (Vec<ComposerContextReference>, String) {
    if !text.contains(MIDDLE) {
        return (Vec::new(), text.to_string());
    }
    let mut found = Vec::new();
    let mut rest = String::new();
    let mut left = text;
    while let Some((open, href, after)) = next_link(left) {
        rest.push_str(&left[..open]);
        found.push(reference(href));
        left = &left[after..];
    }
    rest.push_str(left);
    (found, trim_lines(&rest).to_string())
}

/// Start of the next link, its address without the scheme, and the place after it.
fn next_link(text: &str) -> Option<(usize, &str, usize)> {
    let open = text.find(OPEN)?;
    let from = open + OPEN.len();
    let href = from + text[from..].find(MIDDLE)? + MIDDLE.len();
    let close = href + text[href..].find(')')?;
    Some((open, &text[href..close], close + 1))
}

fn reference(href: &str) -> ComposerContextReference {
    // Swift splits without empty parts: with no id, the query stands in its place.
    let href = href.trim_start_matches('?');
    let (id, query) = match href.split_once('?') {
        Some((id, query)) => (id, Some(query)),
        None => (href, None),
    };
    let record = query
        .and_then(|q| q.strip_prefix("d="))
        .and_then(|d| BASE64.decode(d.replace('+', "-").replace('/', "_")).ok())
        .and_then(|json| serde_json::from_slice::<ComposerContextRecord>(&json).ok());
    let shown = record.as_ref().filter(|r| r.unavailable != Some(true));
    ComposerContextReference {
        context_id: id.to_string(),
        label: shown.map_or("Unavailable context".to_string(), |r| r.display_label()),
        available: shown.is_some(),
        record,
    }
}

impl ComposerContextRecord {
    fn is_unsupported(&self) -> bool {
        !matches!(
            self.kind.as_str(),
            "terminal"
                | "review-comment"
                | "thread"
                | "skill"
                | "mention"
                | "environment"
                | "element"
                | "preview-annotation"
                | "image"
                | "file"
        )
    }

    fn display_label(&self) -> String {
        let or = |v: &Option<String>, default: &str| v.clone().unwrap_or_else(|| default.into());
        let file = self
            .path
            .as_deref()
            .map(|p| last_path_component(p).to_string());
        match self.kind.as_str() {
            "terminal" => {
                let base = or(&self.terminal_label, "Terminal");
                match (self.line_start, self.line_end) {
                    (Some(a), Some(b)) => format!("{base} {a}\u{2013}{b}"),
                    _ => base,
                }
            }
            "review-comment" => file
                .or_else(|| self.pr_number.map(|n| format!("#{n}")))
                .unwrap_or_else(|| "Review comment".into()),
            "thread" => or(&self.title, "Thread"),
            "skill" => format!("${}", or(&self.name, "skill")),
            "mention" => file.unwrap_or_else(|| "File".into()),
            "environment" => or(&self.label, "Machine"),
            "element" => or(&self.element_name, "Element"),
            "preview-annotation" => match &self.page_title {
                Some(title) => title.clone(),
                None => or(&self.page_url, "Page comment"),
            },
            "image" | "file" => or(&self.name, "Attachment"),
            kind => or(&self.label, kind),
        }
    }

    fn prompt_text(&self) -> String {
        if let Some(prompt) = self.prompt.as_ref().filter(|p| !p.is_empty()) {
            return prompt.clone();
        }
        if self.is_unsupported() {
            return self.payload.clone().unwrap_or_default();
        }
        let is = |kind: &str| self.kind == kind;
        let attachment = is("image") || is("file");
        let lines = match (self.line_start, self.line_end) {
            (Some(a), Some(b)) => Some(format!("{a}-{b}")),
            _ => None,
        };
        let changes = self.style_changes.as_ref().map(|c| c.join("\n"));
        let pull_request = self.pr_number.map(|n| {
            let title = self.pr_title.as_deref().unwrap_or("");
            format!("#{n} {title}")
        });
        let fields = [
            ("Kind", Some(&self.kind)),
            ("Terminal", self.terminal_label.as_ref()),
            ("Lines", lines.as_ref()),
            ("Thread", self.title.as_ref()),
            ("Skill", self.name.as_ref().filter(|_| is("skill"))),
            ("Description", self.skill_description.as_ref()),
            ("Path", self.path.as_ref()),
            ("Machine", self.label.as_ref()),
            ("Page", self.page_title.as_ref()),
            ("URL", self.page_url.as_ref()),
            ("Comment", self.comment.as_ref()),
            ("Selection", self.target_summary.as_ref()),
            ("Requested changes", changes.as_ref()),
            ("Element", self.element_name.as_ref()),
            ("Selector", self.selector.as_ref()),
            ("Source", self.source_location.as_ref()),
            ("HTML", self.html_preview.as_ref()),
            ("Styles", self.styles.as_ref()),
            ("File", self.name.as_ref().filter(|_| attachment)),
            (
                "Attachment",
                self.attachment_hash.as_ref().filter(|_| attachment),
            ),
            ("Pull request", pull_request.as_ref()),
        ];
        let mut out: Vec<String> = fields
            .into_iter()
            .filter_map(|(k, v)| v.filter(|v| !v.is_empty()).map(|v| format!("{k}: {v}")))
            .collect();
        out.extend(self.text.clone().filter(|t| !t.is_empty()));
        out.join("\n")
    }

    fn link(&self) -> String {
        let sent = Self {
            prompt: Some(self.prompt_text()),
            ..self.clone()
        };
        let json = serde_json::to_vec(&sent).unwrap_or_default();
        let safe = self
            .display_label()
            .replace('[', "(")
            .replace(']', ")")
            .replace('\n', " ");
        let id = &self.context_id;
        format!("{OPEN}{safe}]({HREF}{id}?d={})", BASE64.encode(json))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(kind: &str) -> ComposerContextRecord {
        ComposerContextRecord {
            context_id: "ctx_1".into(),
            kind: kind.into(),
            ..Default::default()
        }
    }

    fn s(v: &str) -> Option<String> {
        Some(v.into())
    }

    #[test]
    fn labels_by_kind() {
        let defaults = [
            ("terminal", "Terminal"),
            ("review-comment", "Review comment"),
            ("thread", "Thread"),
            ("skill", "$skill"),
            ("mention", "File"),
            ("environment", "Machine"),
            ("element", "Element"),
            ("preview-annotation", "Page comment"),
            ("image", "Attachment"),
            ("file", "Attachment"),
            ("later", "later"),
        ];
        for (kind, label) in defaults {
            assert_eq!(record(kind).display_label(), label);
        }
        let terminal = ComposerContextRecord {
            terminal_label: s("zsh"),
            line_start: Some(3),
            line_end: Some(9),
            ..record("terminal")
        };
        assert_eq!(terminal.display_label(), "zsh 3\u{2013}9");
        let review = ComposerContextRecord {
            pr_number: Some(12),
            ..record("review-comment")
        };
        assert_eq!(review.display_label(), "#12");
        let file = ComposerContextRecord {
            path: s("src/a/b.rs"),
            ..review
        };
        assert_eq!(file.display_label(), "b.rs");
        let page = ComposerContextRecord {
            page_url: s("http://x"),
            ..record("preview-annotation")
        };
        assert_eq!(page.display_label(), "http://x");
    }

    #[test]
    fn prompt_lines_keep_their_order() {
        let r = ComposerContextRecord {
            terminal_label: s("zsh"),
            line_start: Some(1),
            line_end: Some(2),
            name: s("ignored"),
            comment: s(""),
            style_changes: Some(vec!["a".into(), "b".into()]),
            pr_number: Some(7),
            text: s("$ ls"),
            ..record("terminal")
        };
        assert_eq!(
            r.prompt_text(),
            "Kind: terminal\nTerminal: zsh\nLines: 1-2\nRequested changes: a\nb\nPull request: #7 \n$ ls"
        );
        let file = ComposerContextRecord {
            name: s("a.png"),
            attachment_hash: s("h"),
            ..record("image")
        };
        assert_eq!(
            file.prompt_text(),
            "Kind: image\nFile: a.png\nAttachment: h"
        );
        assert!(composer_context_info(file).is_attachment);
    }

    #[test]
    fn unknown_kind_sends_its_payload() {
        let r = ComposerContextRecord {
            payload: s("{\"x\":1}"),
            ..record("later")
        };
        let info = composer_context_info(r.clone());
        assert!(info.unsupported);
        assert_eq!(info.prompt_text, "{\"x\":1}");
        let own = ComposerContextRecord {
            prompt: s("mine"),
            ..r
        };
        assert_eq!(own.prompt_text(), "mine");
    }

    #[test]
    fn link_comes_back_as_the_same_record() {
        let r = ComposerContextRecord {
            title: s("a [b]\nc"),
            thread_id: s("thr"),
            pr_is_draft: Some(true),
            ..record("thread")
        };
        let link = r.link();
        assert!(link.starts_with("[Context: a (b) c](fondation-context://v1/ctx_1?d="));
        assert!(!link.contains('=') || !link.trim_end_matches(')').ends_with('='));
        let (refs, rest) = collect(&format!("Look at {link} please "));
        assert_eq!(rest, "Look at  please");
        let got = refs[0].record.clone().unwrap();
        assert_eq!(got.prompt, Some(r.prompt_text()));
        assert_eq!(
            ComposerContextRecord {
                prompt: None,
                ..got
            },
            r
        );
        assert!(refs[0].available);
    }

    #[test]
    fn json_uses_swift_property_names() {
        let r = ComposerContextRecord {
            html_preview: s("<p>"),
            page_url: s("u"),
            ..record("element")
        };
        assert_eq!(
            serde_json::to_string(&r).unwrap(),
            r#"{"contextId":"ctx_1","kind":"element","pageUrl":"u","htmlPreview":"<p>"}"#
        );
    }

    #[test]
    fn unreadable_reference_is_unavailable() {
        for tail in ["ctx_9", "ctx_9?d=!!", "ctx_9?x=1", "ctx_9?d=e30"] {
            let (refs, rest) = collect(&format!("[Context: a]({HREF}{tail})"));
            assert_eq!(rest, "");
            assert_eq!(refs[0].context_id, "ctx_9");
            assert_eq!(refs[0].label, "Unavailable context");
            assert!(refs[0].record.is_none() && !refs[0].available);
        }
        let gone = ComposerContextRecord {
            unavailable: Some(true),
            ..record("thread")
        };
        let (refs, _) = collect(&gone.link());
        assert!(refs[0].record.is_some() && !refs[0].available);
    }

    #[test]
    fn text_without_a_link_is_untouched() {
        assert_eq!(collect(" a [Context: b] ").1, " a [Context: b] ");
        let open = format!("x [Context: a]({HREF}ctx_1?d=abc");
        assert_eq!(collect(&open).1, open);
    }

    #[test]
    fn new_ids_are_short() {
        let r = new_composer_context("skill".into());
        assert_eq!((r.context_id.len(), r.kind.as_str()), (16, "skill"));
    }
}
