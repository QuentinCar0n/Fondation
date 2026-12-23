//! `ScreensAssistantCitation.swift`: a quote of a reply,
//! `[Assistant quote](fondation-citation://v1/<env>/<thread>/<message>?text=..&start=..&end=..)`.

use crate::logic::percent::{decode_or_raw, encode, query_value};
use crate::logic::swift_text::{collapse, count, longer_than, prefix, trim_lines};

const HREF: &str = "fondation-citation://v1/";
const LABEL: &str = "[Assistant quote](";
const LINK: &str = "[Assistant quote](fondation-citation://v1/";

/// A quote of a reply. `start` and `end` are the offsets written in the link: Swift counts
/// characters (grapheme clusters) there, not UTF-16 units.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AssistantCitation {
    pub environment_id: String,
    pub thread_id: String,
    pub message_id: String,
    pub text: String,
    pub start: i64,
    pub end: i64,
    pub prefix: String,
    pub suffix: String,
    pub comment: Option<String>,
}

/// Where a new quote comes from.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AssistantCitationSource {
    pub environment_id: String,
    pub thread_id: String,
    pub message_id: String,
}

/// A quote with what its chip shows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AssistantCitationChip {
    pub citation: AssistantCitation,
    /// The comment, else the text, on one line of 64 characters at most.
    pub label: String,
    pub accessibility_label: String,
}

/// The quotes of a text, and the text without their links.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AssistantCitations {
    pub chips: Vec<AssistantCitationChip>,
    pub rest: String,
}

fn clean_comment(comment: Option<&str>) -> Option<String> {
    let c = trim_lines(comment?);
    (!c.is_empty()).then(|| c.to_string())
}

/// A quote of `text` with no known place in the reply (start 0, end its length).
#[uniffi::export]
pub fn assistant_citation(
    source: AssistantCitationSource,
    text: String,
    comment: Option<String>,
) -> AssistantCitation {
    AssistantCitation {
        environment_id: source.environment_id,
        thread_id: source.thread_id,
        message_id: source.message_id,
        start: 0,
        end: count(&text) as i64,
        prefix: String::new(),
        suffix: String::new(),
        comment: clean_comment(comment.as_deref()),
        text,
    }
}

/// The quote as it goes into a message: `[Assistant quote](<href>)`.
#[uniffi::export]
pub fn assistant_citation_link(citation: AssistantCitation) -> String {
    format!("{LABEL}{})", assistant_citation_href(citation))
}

/// The address of a quote.
#[uniffi::export]
pub fn assistant_citation_href(citation: AssistantCitation) -> String {
    let enc = |s: &str| encode(s, "-._~");
    let mut href = format!(
        "{HREF}{}/{}/{}?text={}&start={}&end={}&prefix={}&suffix={}",
        enc(&citation.environment_id),
        enc(&citation.thread_id),
        enc(&citation.message_id),
        enc(&citation.text),
        citation.start,
        citation.end,
        enc(&citation.prefix),
        enc(&citation.suffix),
    );
    if let Some(comment) = clean_comment(citation.comment.as_deref()) {
        href.push_str("&comment=");
        href.push_str(&enc(&comment));
    }
    href
}

/// Reads the address of a quote; none when a part or the text, start or end is missing.
#[uniffi::export]
pub fn parse_assistant_citation(href: String) -> Option<AssistantCitation> {
    parse(&href)
}

pub(crate) fn parse(href: &str) -> Option<AssistantCitation> {
    let path = href.strip_prefix(HREF)?;
    let path = path.split('?').find(|p| !p.is_empty())?;
    let parts: Vec<String> = path.split('/').map(decode_or_raw).collect();
    let [environment_id, thread_id, message_id] = parts.try_into().ok()?;
    let value = |name| query_value(href, name);
    let number = |name| value(name)?.parse::<i64>().ok();
    Some(AssistantCitation {
        environment_id,
        thread_id,
        message_id,
        text: value("text")?,
        start: number("start")?,
        end: number("end")?,
        prefix: value("prefix").unwrap_or_default(),
        suffix: value("suffix").unwrap_or_default(),
        comment: clean_comment(value("comment").as_deref()),
    })
}

pub(crate) fn label(citation: &AssistantCitation) -> String {
    let comment = clean_comment(citation.comment.as_deref());
    let preview = collapse(comment.as_deref().unwrap_or(&citation.text));
    if longer_than(&preview, 64) {
        format!("{}…", prefix(&preview, 64))
    } else {
        preview
    }
}

/// The quotes of a message and the rest of its text, trimmed. A link that cannot be read stays in
/// the rest; a text without a quote comes back as it is.
#[uniffi::export]
pub fn collect_assistant_citations(text: String) -> AssistantCitations {
    let (citations, rest) = collect(&text);
    let chip = |citation: AssistantCitation| {
        let label = label(&citation);
        AssistantCitationChip {
            accessibility_label: format!("Assistant quote, {label}"),
            label,
            citation,
        }
    };
    AssistantCitations {
        chips: citations.into_iter().map(chip).collect(),
        rest,
    }
}

pub(crate) fn collect(text: &str) -> (Vec<AssistantCitation>, String) {
    if !text.contains(LINK) {
        return (Vec::new(), text.to_string());
    }
    let mut found = Vec::new();
    let mut rest = String::new();
    let mut left = text;
    while let Some(at) = left.find(LINK) {
        let href = &left[at + LABEL.len()..];
        let Some(end) = href.find(')') else { break };
        let after = at + LABEL.len() + end + 1;
        rest.push_str(&left[..at]);
        match parse(&href[..end]) {
            Some(citation) => found.push(citation),
            None => rest.push_str(&left[at..after]),
        }
        left = &left[after..];
    }
    rest.push_str(left);
    (found, trim_lines(&rest).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn quote(text: &str, comment: Option<&str>) -> AssistantCitation {
        let source = AssistantCitationSource {
            environment_id: "env 1".into(),
            thread_id: "thr/2".into(),
            message_id: "msg".into(),
        };
        assistant_citation(source, text.into(), comment.map(Into::into))
    }

    #[test]
    fn link_has_a_fixed_order_and_strict_escapes() {
        let link = assistant_citation_link(quote("a+b (é)", Some("  why?\n")));
        assert_eq!(
            link,
            "[Assistant quote](fondation-citation://v1/env%201/thr%2F2/msg?text=a%2Bb%20%28%C3%A9%29\
             &start=0&end=7&prefix=&suffix=&comment=why%3F)"
        );
        assert!(!assistant_citation_link(quote("x", Some("  "))).contains("comment"));
    }

    #[test]
    fn end_counts_characters() {
        assert_eq!(quote("👨‍👩‍👧é", None).end, 2);
    }

    #[test]
    fn parse_reads_what_link_writes() {
        let mut q = quote("line one\nline (two) & more", Some("note"));
        q.start = 12;
        q.end = 40;
        q.prefix = "before=".into();
        q.suffix = "#after".into();
        assert_eq!(parse(&assistant_citation_href(q.clone())), Some(q));
    }

    #[test]
    fn parse_needs_three_parts_text_and_numbers() {
        let p = |tail: &str| parse(&format!("{HREF}{tail}"));
        assert!(p("e/t/m?text=x&start=0&end=1").is_some());
        assert!(p("e/t?text=x&start=0&end=1").is_none());
        assert!(p("e/t/m/n?text=x&start=0&end=1").is_none());
        assert!(
            p("e//m?text=x&start=0&end=1").is_some(),
            "an empty part counts"
        );
        assert!(p("e/t/m?start=0&end=1").is_none());
        assert!(p("e/t/m?text=x&start=a&end=1").is_none());
        assert!(p("e/t/m?text=x&start=0").is_none());
        assert!(parse("fondation-citation://v2/e/t/m?text=x&start=0&end=1").is_none());
    }

    #[test]
    fn collect_takes_links_out_of_the_text() {
        let a = assistant_citation_link(quote("first", None));
        let b = assistant_citation_link(quote("second", Some("look")));
        let got = collect_assistant_citations(format!("  {a}\n{b}\nWhy?\n"));
        let labels: Vec<&str> = got.chips.iter().map(|c| c.label.as_str()).collect();
        assert_eq!(labels, ["first", "look"]);
        assert_eq!(got.chips[0].accessibility_label, "Assistant quote, first");
        assert_eq!(got.rest, "Why?");
    }

    #[test]
    fn collect_keeps_what_it_cannot_read() {
        let untouched = collect_assistant_citations("  plain \n".into());
        assert_eq!(untouched.rest, "  plain \n");
        let broken = format!("a {LINK}only/two?text=x) b");
        assert_eq!(collect_assistant_citations(broken.clone()).rest, broken);
        let open = format!("a {LINK}e/t/m?text=x&start=0&end=1");
        let got = collect_assistant_citations(open.clone());
        assert_eq!((got.chips.len(), got.rest), (0, open));
    }

    #[test]
    fn label_is_one_short_line() {
        assert_eq!(label(&quote(" a \n\n b\tc ", None)), "a b c");
        assert_eq!(label(&quote(&"x".repeat(64), None)).len(), 64);
        let long = label(&quote(&"é".repeat(65), None));
        assert_eq!(long, format!("{}…", "é".repeat(64)));
    }
}
