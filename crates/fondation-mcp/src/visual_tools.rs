//! The tools that show something in a conversation (`html_render`, `html_preview`, `html_read`,
//! `media_send`): their design rules, their guide and their schemas.
//!
//! One text for every agent (#32). Claude, Codex and ACP agents get [`DESIGN_RULES`] as a session
//! note and the tools from their session server (`visual_mcp.rs` of fondation-remote); the native
//! bots engine puts the same text in its system prompt. Both declare the tools from [`native_specs`].

use serde_json::{Value, json};

/// The rules every agent receives, whatever its provider. Kept short: they are in every session.
pub const DESIGN_RULES: &str = "\
## Showing things in this chat
- `html_render` shows a chart, table, report, diagram, form or small app as one card. Give `title`, `kind` and `html` (body markup is enough).
- Keep the `artifact_id` it returns. To change that artifact, call `html_render` again with the same `artifact_id`: never make a second card. `html_read` gives back its source. When the page will take you a while, first call with only `title` and `kind`.
- `media_send` shows images, a video or an audio file from the project or the temporary folder. Say what it shows in `alt`.
- Design for a phone first: 320 px wide, one column, no sideways scroll, no fixed width, sizes in rem, nothing under 0.75rem.
- Use the built-in blocks (`fd-chart`, `fd-table`, `fd-metrics`, `fd-flow`, `fd-timeline`, `fd-form`, `fd-card`) and the `var(--fd-...)` colors. They follow the app's theme, dark mode and text size. Call `html_preview` without `html` for their markup.
- Pages have no network and no library: put the data in the page. Real data only, one idea per card, no decoration.
- Pass `design: \"own\"` only when the user wants a page with its own strong identity.";

/// The markup of the blocks, answered by `html_preview` without `html`.
pub const BLOCK_GUIDE: &str = r##"Blocks of a Fondation artifact. Send only body markup; the style and the script are added for you.

CARD
<section class="fd-card"><h2>Focus time</h2><p>3 h 20 min today.</p></section>

METRICS (label, number, unit, note)
<div class="fd-metrics"><div class="fd-metric"><span>Steps</span><b>8,412</b><i>steps</i><small>12% more than usual</small></div></div>

CHART (type bar or line; one series, or up to four in data-series)
<figure class="fd-chart" data-type="bar" data-labels="Mon,Tue,Wed" data-values="42,38,51" data-unit="min"><figcaption>Focus per day</figcaption></figure>
<figure class="fd-chart" data-type="line" data-labels="Mon,Tue,Wed" data-series='[{"name":"iPhone","values":[4,6,5]},{"name":"Mac","values":[7,5,9]}]'><figcaption>Sessions</figcaption></figure>
data-goal="45" draws a goal line.

TABLE (rows stack on a narrow screen when there are more than three columns; class="fd-num" on number cells)
<table class="fd-table"><caption>Runs</caption><thead><tr><th>Branch</th><th class="fd-num">Time</th></tr></thead><tbody><tr><td>main</td><td class="fd-num">4:12</td></tr></tbody></table>

DIAGRAM (steps from top to bottom; a nested list draws branches side by side)
<ol class="fd-flow"><li><b>Phone</b><span>Records audio</span></li><li><b>Mac</b><ul><li><b>Whisper</b></li><li><b>Apple speech</b></li></ul></li></ol>

TIMELINE (data-state: done, now, next or failed)
<ol class="fd-timeline"><li data-state="done"><time>09:12</time><b>Build</b><span>Passed in 4 min</span></li></ol>

FORM (values come back to the chat as a draft the user sends)
<form class="fd-form" name="trip"><label>City<input name="city"></label><label><input type="checkbox" name="hotel">Hotel</label><button>Use these answers</button></form>

NOTE
<p class="fd-note">Only 2 readings this week.</p>

TOKENS
Colors: --fd-page --fd-card --fd-inset --fd-ink --fd-ink-2 --fd-line --fd-grid --fd-accent --fd-on-accent --fd-link --fd-code, and per hue --fd-blue, --fd-blue-ink (also orange, purple, mint, green, red, teal, graphite). The -ink step is for text.
Shape: --fd-radius --fd-radius-in --fd-pad --fd-gap. Type: --fd-font --fd-title --fd-number --fd-mono.
Script: the page gets a `fondationtheme` event on `document` when the theme, mode or text size changes.
"##;

/// Kinds an artifact can have. Anything else is stored as `page`.
pub const KINDS: &[&str] = &[
    "page",
    "report",
    "chart",
    "table",
    "diagram",
    "dashboard",
    "form",
    "app",
];

const RENDER_DESC: &str = "Show an HTML chart, table, report, diagram, form or small app as one card in the chat, or update that card. Returns artifact_id: pass it again to change the same artifact (a new version), never create a second one.";
const PREVIEW_DESC: &str = "Check the HTML of a page before html_render: errors, warnings and the height it needs. Without html: the markup of the built-in blocks.";
const READ_DESC: &str = "Read the HTML source and the version list of an artifact of this chat (artifact_id, optional version).";
const MEDIA_DESC: &str = "Show images, a video or an audio file in the chat. Files come from the project folder or the temporary folder. Several images make one group.";

/// Input schema of a tool of this module, `None` for any other tool.
pub fn input_schema(tool: &str) -> Option<Value> {
    let text = |d: &str| json!({ "type": "string", "description": d });
    let height = json!({ "type": "integer", "minimum": 80, "maximum": 1600, "description": "Height of the page in px at 390 px wide. Estimated when absent." });
    let v = match tool {
        "html_render" => json!({
            "type": "object",
            "properties": {
                "title": text("A few words naming the artifact."),
                "kind": { "type": "string", "enum": KINDS },
                "html": text("The page: body markup, or a whole document. Leave out to announce a page you are about to write."),
                "artifact_id": text("The artifact to update (from an earlier html_render)."),
                "note": text("What changed in this version, in a few words."),
                "height": height,
                "design": { "type": "string", "enum": ["fondation", "own"], "description": "own: no Fondation style, for a page with its own identity." },
                "failed_reason": text("With artifact_id and without html: you give up on this page. One plain sentence.")
            }
        }),
        "html_preview" => json!({
            "type": "object",
            "properties": {
                "html": text("The page to check. Leave out to get the markup of the built-in blocks."),
                "height": height
            }
        }),
        "html_read" => json!({
            "type": "object",
            "properties": {
                "artifact_id": text("The artifact to read."),
                "version": { "type": "integer", "minimum": 1, "description": "Default: the current one." }
            },
            "required": ["artifact_id"]
        }),
        "media_send" => json!({
            "type": "object",
            "properties": {
                "files": {
                    "type": "array",
                    "minItems": 1,
                    "maxItems": 20,
                    "items": {
                        "type": "object",
                        "properties": {
                            "path": text("Absolute path, or a path in the project folder."),
                            "alt": text("What the file shows."),
                            "caption": text("One line shown under it.")
                        },
                        "required": ["path"]
                    }
                },
                "caption": text("One line for the whole group.")
            },
            "required": ["files"]
        }),
        _ => return None,
    };
    Some(v)
}

/// `(name, description, input schema)` of the tools, for the session server `fondation-visuals` and for the
/// native bots engine, which has no MCP session.
pub fn native_specs() -> Vec<(&'static str, &'static str, Value)> {
    [
        ("html_render", RENDER_DESC),
        ("html_preview", PREVIEW_DESC),
        ("html_read", READ_DESC),
        ("media_send", MEDIA_DESC),
    ]
    .into_iter()
    .map(|(n, d)| (n, d, input_schema(n).unwrap_or_default()))
    .collect()
}

pub(crate) const fn description(tool: Tool) -> &'static str {
    match tool {
        Tool::Render => RENDER_DESC,
        Tool::Read => READ_DESC,
        Tool::Media => MEDIA_DESC,
    }
}

pub(crate) enum Tool {
    Render,
    Read,
    Media,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_rules_stay_short_and_name_every_block_of_the_guide() {
        assert!(DESIGN_RULES.len() < 1_900, "{}", DESIGN_RULES.len());
        for block in [
            "fd-chart",
            "fd-table",
            "fd-metrics",
            "fd-flow",
            "fd-timeline",
            "fd-form",
            "fd-card",
        ] {
            assert!(DESIGN_RULES.contains(block), "{block}");
            assert!(
                BLOCK_GUIDE.contains(&format!("class=\"{block}\"")),
                "{block}"
            );
        }
    }

    #[test]
    fn the_shown_tools_have_a_schema() {
        for t in ["html_render", "html_preview", "html_read", "media_send"] {
            assert!(input_schema(t).is_some(), "{t}");
            assert!(crate::TOOL_CATALOG.iter().any(|c| c.name == t), "{t}");
        }
        assert!(input_schema("delegate_task").is_none());
        // The bots of the native engine get the same tools: the rules name every one of them.
        let native: Vec<_> = native_specs().into_iter().map(|s| s.0).collect();
        assert_eq!(
            native,
            ["html_render", "html_preview", "html_read", "media_send"]
        );
        assert!(native.iter().all(|t| DESIGN_RULES.contains(t)));
    }
}
