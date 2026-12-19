//! `html` toolkit: `html_preview` checks an HTML visual, `html_render` puts it in a thread.
//!
//! The apps show a visual in a `WKWebView` loaded with `loadHTMLString(html, baseURL: nil)`:
//! no relative URL resolves, a remote resource needs the network, and the frame keeps the
//! height the item carries. `html_preview` reports exactly these problems before the render,
//! and `html_render` refuses what `html_preview` calls an error.

use std::sync::Arc;

use fondation_protocol::{CommandEnvelope, OrchestrationCommand, TurnItem, TurnItemKind};
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

/// Largest visual a thread keeps: the item lives in every timeline page that holds it.
pub(crate) const MAX_BYTES: usize = 1024 * 1024;
const DEFAULT_HEIGHT: u32 = 320;
const MIN_HEIGHT: u32 = 80;
const MAX_HEIGHT: u32 = 1600;

pub(crate) fn handles(tool: &str) -> bool {
    matches!(tool, "html_preview" | "html_render")
}

pub(crate) async fn call_tool(
    rt: &Arc<FondationRuntime>,
    tool: &str,
    args: &Value,
) -> Result<Value, String> {
    match tool {
        "html_preview" => Ok(preview(args)),
        "html_render" => render(rt, args),
        _ => Err(format!("not_implemented: {tool}")),
    }
}

/// What `html_preview` finds in a visual.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Report {
    pub errors: Vec<String>,
    pub warnings: Vec<String>,
    pub content_height: u32,
}

fn html_arg(args: &Value) -> &str {
    args.get("html").and_then(Value::as_str).unwrap_or("")
}

fn height_arg(args: &Value) -> Option<u32> {
    args.get("height")
        .or_else(|| args.get("height_px"))
        .and_then(Value::as_u64)
        .map(|h| h.clamp(u64::from(MIN_HEIGHT), u64::from(MAX_HEIGHT)) as u32)
}

fn preview(args: &Value) -> Value {
    let html = html_arg(args);
    let r = check(html, height_arg(args));
    json!({
        "ok": r.errors.is_empty(),
        "bytes": html.len(),
        "contentHeight": r.content_height,
        "errors": r.errors,
        "warnings": r.warnings,
    })
}

/// Checks a visual as the apps will load it.
pub(crate) fn check(html: &str, height: Option<u32>) -> Report {
    let mut r = Report {
        content_height: height.unwrap_or_else(|| estimate_height(html)),
        ..Report::default()
    };
    let lower = html.to_ascii_lowercase();
    if html.trim().is_empty() {
        r.errors.push("html is empty".into());
        return r;
    }
    if html.len() > MAX_BYTES {
        r.errors.push(format!(
            "html is {} bytes, the limit is {MAX_BYTES}",
            html.len()
        ));
    }
    if !lower.contains('<') {
        r.errors
            .push("html has no tag: the page would show it as plain text".into());
    }
    for tag in ["script", "style", "svg"] {
        let opened = count_tags(&lower, &format!("<{tag}"));
        let closed = count_tags(&lower, &format!("</{tag}"));
        if opened != closed {
            r.errors.push(format!(
                "<{tag}> opened {opened} times, closed {closed} times"
            ));
        }
    }
    let remote = remote_refs(&lower);
    if !remote.is_empty() {
        r.warnings.push(format!(
            "loads {} remote resource(s) (first: {}): the visual is blank offline",
            remote.len(),
            remote[0]
        ));
    }
    if has_relative_refs(&lower) {
        r.warnings.push(
            "relative src/href: the page has no base URL, inline the resource (data: URL or inline code)"
                .into(),
        );
    }
    if lower.contains("<iframe") {
        r.warnings
            .push("<iframe>: nested pages often refuse to load in the inline view".into());
    }
    r
}

/// `<tag>`, `<tag ...>` or `</tag>` (by `needle`), not `<tagname>`.
fn count_tags(lower: &str, needle: &str) -> usize {
    lower
        .match_indices(needle)
        .filter(|(i, _)| {
            lower[i + needle.len()..]
                .chars()
                .next()
                .is_some_and(|c| c == '>' || c.is_ascii_whitespace() || c == '/')
        })
        .count()
}

/// Values of `src=` / `href=` attributes and CSS `url(...)`.
fn attr_values(lower: &str) -> Vec<&str> {
    let mut out = Vec::new();
    for key in ["src=", "href=", "url("] {
        for (i, _) in lower.match_indices(key) {
            let rest = lower[i + key.len()..].trim_start_matches(['"', '\'']);
            let end = rest
                .find(|c: char| matches!(c, '"' | '\'' | ')' | '>') || c.is_ascii_whitespace())
                .unwrap_or(rest.len());
            out.push(&rest[..end]);
        }
    }
    out
}

fn remote_refs(lower: &str) -> Vec<String> {
    attr_values(lower)
        .into_iter()
        .filter(|v| v.starts_with("http://") || v.starts_with("https://") || v.starts_with("//"))
        .map(str::to_string)
        .collect()
}

fn has_relative_refs(lower: &str) -> bool {
    attr_values(lower).into_iter().any(|v| {
        !v.is_empty()
            && !v.starts_with('#')
            && !v.contains(':')
            && !v.starts_with("//")
            && !v.starts_with('{')
            && !v.starts_with('$')
    })
}

/// Height the frame needs: the largest fixed pixel height of the root elements a visual draws
/// in (`height="N"` or `height: Npx`), plus a margin; the default when there is none.
fn estimate_height(html: &str) -> u32 {
    let lower = html.to_ascii_lowercase();
    let mut best: Option<u32> = None;
    for key in ["height=\"", "height='", "height:"] {
        for (i, _) in lower.match_indices(key) {
            if i > 0 && lower.as_bytes()[i - 1].is_ascii_alphanumeric() {
                continue; // max-height, line-height
            }
            if i > 0 && lower.as_bytes()[i - 1] == b'-' {
                continue;
            }
            let rest = lower[i + key.len()..].trim_start();
            let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
            let after = &rest[digits.len()..];
            let is_px = key != "height:" || after.starts_with("px");
            if let (true, Ok(n)) = (is_px, digits.parse::<u32>()) {
                best = Some(best.map_or(n, |b| b.max(n)));
            }
        }
    }
    best.map_or(DEFAULT_HEIGHT, |h| (h + 24).clamp(MIN_HEIGHT, MAX_HEIGHT))
}

fn render(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let html = html_arg(args);
    let report = check(html, height_arg(args));
    if !report.errors.is_empty() {
        return Err(format!(
            "html_render refused: {} (run html_preview to check a visual)",
            report.errors.join("; ")
        ));
    }
    let tid = args
        .get("thread_id")
        .and_then(Value::as_str)
        .map(String::from)
        .or_else(|| {
            rt.store
                .get_shell_snapshot(rt.descriptor())
                .ok()
                .and_then(|s| s.active_threads.first().map(|t| t.id.clone()))
        })
        .ok_or_else(|| "no active thread for html_render".to_string())?;
    let title = args
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("Visual")
        .to_string();
    let st = rt.store.load_orchestrator_state().unwrap_or_default();
    let ord = *st.next_ordinal.get(&tid).unwrap_or(&2);
    let item = TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: tid,
        run_id: "html_render".into(),
        ordinal: ord,
        created_at_ms: now_ms(),
        updated_at_ms: now_ms(),
        kind: TurnItemKind::HtmlVisual {
            title,
            html: html.to_string(),
            height_px: report.content_height,
        },
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("html_{}", item.id),
        command: OrchestrationCommand::ProviderItemUpserted { item },
    })?;
    Ok(json!({
        "rendered": true,
        "contentHeight": report.content_height,
        "warnings": report.warnings,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_or_untagged_html_is_an_error() {
        assert_eq!(check("  ", None).errors, vec!["html is empty".to_string()]);
        assert!(!check("hello", None).errors.is_empty());
    }

    #[test]
    fn unclosed_script_is_an_error() {
        let r = check("<div></div><script>let a = 1;", None);
        assert_eq!(r.errors.len(), 1, "{:?}", r.errors);
        assert!(r.errors[0].starts_with("<script>"));
        // <scripts> or <svgfoo> are not the tag.
        assert!(check("<p><svgfoo></svgfoo></p>", None).errors.is_empty());
    }

    #[test]
    fn oversize_html_is_an_error() {
        let big = format!("<p>{}</p>", "x".repeat(MAX_BYTES));
        assert!(check(&big, None).errors[0].contains("limit"));
    }

    #[test]
    fn remote_and_relative_resources_are_warnings() {
        let r = check(
            r#"<script src="https://cdn.example/chart.js"></script><img src="logo.png">"#,
            None,
        );
        assert!(r.errors.is_empty(), "{:?}", r.errors);
        assert_eq!(r.warnings.len(), 2, "{:?}", r.warnings);
        assert!(r.warnings[0].contains("https://cdn.example/chart.js"));
        assert!(r.warnings[1].contains("relative"));
        let inline = check(
            r##"<a href="#top">x</a><img src="data:image/png;base64,AA"><svg></svg>"##,
            None,
        );
        assert!(inline.warnings.is_empty(), "{:?}", inline.warnings);
    }

    #[test]
    fn height_comes_from_the_argument_then_the_markup() {
        assert_eq!(check("<p>x</p>", Some(500)).content_height, 500);
        assert_eq!(check("<p>x</p>", None).content_height, DEFAULT_HEIGHT);
        assert_eq!(
            check(r#"<svg height="400"></svg>"#, None).content_height,
            424
        );
        assert_eq!(
            check(
                "<div style=\"height: 600px; line-height: 900px\"></div>",
                None
            )
            .content_height,
            624
        );
        assert_eq!(
            check("<div style=\"max-height: 900px\"></div>", None).content_height,
            DEFAULT_HEIGHT
        );
        assert_eq!(
            check("<canvas height=\"9000\"></canvas>", None).content_height,
            MAX_HEIGHT
        );
        assert_eq!(height_arg(&json!({ "height": 5 })), Some(MIN_HEIGHT));
    }
}
