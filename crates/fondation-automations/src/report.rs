//! One-page fix report (SPEC section 6), laid out like the mockup's report page: header, key
//! facts, cause, what-changed diagram, diff excerpt, before/after screenshots, verification.
//! Self-contained HTML (images inlined) that the PDF renderer prints on A4.

use std::path::{Path, PathBuf};

use base64::Engine;

use crate::diagram::{self, escape};
use crate::host::DiffInfo;
use crate::model::{CostSource, ItemStatus};
use crate::summary::FixSummary;

#[derive(Debug, Clone)]
pub struct Shot {
    pub label: String,
    pub path: PathBuf,
}

/// Before/after pairs found in the evidence folder: `before-*.png` and `after-*.png`, in name
/// order, plus any other PNG as an "after".
pub fn collect_shots(dir: &Path) -> (Vec<Shot>, Vec<Shot>) {
    let mut before = Vec::new();
    let mut after = Vec::new();
    let Ok(rd) = std::fs::read_dir(dir) else {
        return (before, after);
    };
    let mut files: Vec<PathBuf> = rd
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| matches!(e.to_ascii_lowercase().as_str(), "png" | "jpg" | "jpeg"))
        })
        .collect();
    files.sort();
    for p in files {
        let name = p
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or_default()
            .to_string();
        // "before-usage-ring" reads "usage ring" under the "Before" caption.
        let label = name
            .trim_start_matches("before")
            .trim_start_matches("after")
            .trim_matches(['-', '_'])
            .replace(['-', '_'], " ");
        let shot = Shot { label, path: p };
        if name.starts_with("before") {
            before.push(shot);
        } else {
            after.push(shot);
        }
    }
    (before, after)
}

pub struct ReportInput<'a> {
    pub automation_name: &'a str,
    pub repo: &'a str,
    pub number: u64,
    pub title: &'a str,
    pub url: &'a str,
    pub status: ItemStatus,
    pub tries: u32,
    pub duration_ms: i64,
    pub cost_usd: f64,
    pub cost_source: CostSource,
    pub branch: Option<&'a str>,
    pub pr_url: Option<&'a str>,
    pub summary: Option<&'a FixSummary>,
    pub diff: Option<&'a DiffInfo>,
    pub before: &'a [Shot],
    pub after: &'a [Shot],
    /// Why there are no screenshots, when there are none.
    pub shots_note: Option<&'a str>,
    /// Why the item is not fixed, when it is not.
    pub failure: Option<&'a str>,
    /// Local date and time line of the header ("17 Dec 2026 · 02:14").
    pub generated_at: &'a str,
}

fn data_uri(p: &Path) -> Option<String> {
    let bytes = std::fs::read(p).ok()?;
    let mime = match p.extension().and_then(|e| e.to_str()) {
        Some("jpg") | Some("jpeg") => "image/jpeg",
        _ => "image/png",
    };
    Some(format!(
        "data:{mime};base64,{}",
        base64::engine::general_purpose::STANDARD.encode(bytes)
    ))
}

pub fn pr_number(url: &str) -> Option<&str> {
    url.trim_end_matches('/')
        .rsplit('/')
        .next()
        .filter(|n| n.chars().all(|c| c.is_ascii_digit()) && !n.is_empty())
}

pub fn format_duration(ms: i64) -> String {
    let mins = (ms as f64 / 60_000.0).round() as i64;
    if mins < 1 {
        format!("{} s", (ms / 1000).max(0))
    } else if mins < 60 {
        format!("{mins} min")
    } else {
        format!("{} h {:02}", mins / 60, mins % 60)
    }
}

fn status_label(s: ItemStatus) -> &'static str {
    match s {
        ItemStatus::Fixed => "Fixed",
        ItemStatus::Failed => "Failed",
        ItemStatus::Blocked => "Blocked",
        ItemStatus::Skipped => "Skipped",
        ItemStatus::Running => "Running",
        ItemStatus::Waiting => "Needs you",
        ItemStatus::Queued => "Queued",
    }
}

fn diff_html(excerpt: &str, max_lines: usize) -> String {
    let mut out = String::new();
    let mut n = 0;
    for line in excerpt.lines() {
        if line.starts_with("diff --git") || line.starts_with("index ") {
            continue;
        }
        if n >= max_lines {
            out.push_str("<span class=\"ctx\">…</span>\n");
            break;
        }
        let class = if line.starts_with("+++") || line.starts_with("---") {
            "file"
        } else if line.starts_with('+') {
            "p"
        } else if line.starts_with('-') {
            "m"
        } else if line.starts_with("@@") {
            "hunk"
        } else {
            "ctx"
        };
        out.push_str(&format!(
            "<span class=\"{class}\">{}</span>\n",
            escape(line)
        ));
        n += 1;
    }
    out
}

const CSS: &str = r#"
@page { size: A4; margin: 0; }
* { box-sizing: border-box; }
html, body { margin: 0; background: #fff; }
body { width: 595px; padding: 34px 38px 30px; color: #1a1a1e; font: 10.5px/1.5 -apple-system, "SF Pro Text", Helvetica, Arial, sans-serif; -webkit-print-color-adjust: exact; }
.brand { display: flex; justify-content: space-between; color: #8a8a93; font-size: 8.5px; text-transform: uppercase; letter-spacing: .08em; }
h1 { font-size: 17px; line-height: 1.25; margin: 10px 0 3px; letter-spacing: -.2px; }
.sub { color: #666; font-size: 9.5px; }
.sub b { color: #1a1a1e; font-weight: 600; }
.kv { display: grid; grid-template-columns: repeat(4, 1fr); gap: 6px; margin: 12px 0 4px; }
.kv div { background: #f4f4f6; border-radius: 6px; padding: 6px 8px; font-weight: 600; font-size: 10.5px; }
.kv span { display: block; color: #8a8a93; font-size: 8px; font-weight: 500; text-transform: uppercase; letter-spacing: .05em; }
.kv .fixed { color: #15803d; } .kv .failed { color: #b91c1c; } .kv .blocked { color: #b45309; }
h2 { font-size: 11.5px; margin: 14px 0 4px; color: #db2777; break-after: avoid; }
p { margin: 0 0 4px; }
.diag { margin: 6px 0 4px; }
.diag svg { width: 100%; height: auto; }
ul.changes { margin: 4px 0; padding-left: 14px; }
ul.changes li { margin: 1px 0; }
code, .code { font-family: ui-monospace, Menlo, monospace; }
.code { font-size: 8px; line-height: 1.45; background: #f6f6f8; border-radius: 6px; padding: 7px 9px; margin-top: 6px; white-space: pre-wrap; word-break: break-all; }
.code .m { color: #b91c1c; } .code .p { color: #15803d; } .code .hunk { color: #7c3aed; } .code .file { color: #52525b; font-weight: 600; } .code .ctx { color: #52525b; }
.shots { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; margin-top: 4px; }
.shot { border: 1px solid #e4e4e8; border-radius: 6px; overflow: hidden; break-inside: avoid; }
.shot img { display: block; width: 100%; max-height: 300px; object-fit: contain; background: #111; }
.shot .lab { font-size: 8.5px; color: #666; padding: 3px 6px; }
.note { color: #6b6b75; font-style: italic; }
.fail { background: #fef2f2; color: #991b1b; border-radius: 6px; padding: 6px 8px; margin-top: 8px; }
.verify td { padding: 1px 10px 1px 0; vertical-align: top; }
.verify td:first-child { color: #8a8a93; white-space: nowrap; }
.foot { margin-top: 16px; padding-top: 7px; border-top: 1px solid #ececf0; color: #9a9aa3; font-size: 8px; display: flex; justify-content: space-between; }
"#;

/// The report page. Every section is always present (with a note when its data is missing) so
/// a morning reader finds them in the same place.
pub fn html(i: &ReportInput<'_>) -> String {
    let s = i.summary;
    let files = i.diff.map(|d| d.files.len()).unwrap_or(0);
    let files_fact = match i.diff {
        Some(d) => format!("{} (+{} −{})", files, d.added, d.removed),
        None => "—".into(),
    };
    let tests_fact = match s {
        Some(s) if s.tests.total > 0 || s.tests.passed > 0 => {
            format!("{} / {}", s.tests.passed, s.tests.total.max(s.tests.passed))
        }
        _ => "—".into(),
    };
    let pr = i
        .pr_url
        .map(|u| match pr_number(u) {
            Some(n) => format!(" · draft PR <b>#{n}</b>"),
            None => " · draft PR".into(),
        })
        .unwrap_or_default();
    let branch = i
        .branch
        .map(|b| format!(" · branch <b>{}</b>", escape(b)))
        .unwrap_or_default();

    let cause = s
        .map(|s| s.cause.trim())
        .filter(|c| !c.is_empty())
        .map(escape)
        .unwrap_or_else(|| "<span class=\"note\">The agent gave no cause.</span>".into());

    let nodes = diagram::nodes(s, i.diff.map(|d| d.files.as_slice()).unwrap_or(&[]));
    let svg = diagram::svg(&nodes);
    let changes: String = s
        .map(|s| {
            s.changes
                .iter()
                .filter(|c| !c.file.is_empty())
                .take(8)
                .map(|c| {
                    format!(
                        "<li><code>{}</code>{}</li>",
                        escape(&c.file),
                        if c.what.is_empty() {
                            String::new()
                        } else {
                            format!(" — {}", escape(&c.what))
                        }
                    )
                })
                .collect()
        })
        .unwrap_or_default();
    let changed_section = format!(
        "{}{}{}",
        if svg.is_empty() {
            "<p class=\"note\">No change to draw.</p>".to_string()
        } else {
            format!("<div class=\"diag\">{svg}</div>")
        },
        if changes.is_empty() {
            String::new()
        } else {
            format!("<ul class=\"changes\">{changes}</ul>")
        },
        match i.diff {
            Some(d) if !d.excerpt.trim().is_empty() => {
                format!("<div class=\"code\">{}</div>", diff_html(&d.excerpt, 42))
            }
            _ => String::new(),
        }
    );

    let shot_html = |list: &[Shot], prefix: &str| -> String {
        list.iter()
            .filter_map(|sh| {
                data_uri(&sh.path).map(|uri| {
                    let lab = if sh.label.is_empty() {
                        prefix.to_string()
                    } else {
                        format!("{prefix} · {}", escape(&sh.label))
                    };
                    format!("<div class=\"shot\"><img src=\"{uri}\"><div class=\"lab\">{lab}</div></div>")
                })
            })
            .collect::<String>()
    };
    let shots = if i.before.is_empty() && i.after.is_empty() {
        format!(
            "<p class=\"note\">No screenshots: {}</p>",
            escape(i.shots_note.unwrap_or("the agent captured none."))
        )
    } else {
        format!(
            "<div class=\"shots\">{}{}</div>",
            shot_html(i.before, "Before"),
            shot_html(i.after, "After")
        )
    };

    let mut verify = String::new();
    if let Some(s) = s {
        let t = &s.tests;
        let result = if t.total > 0 || t.passed > 0 || t.failed > 0 {
            format!(
                "{} passed, {} failed{}",
                t.passed,
                t.failed,
                if t.failed == 0 { " ✓" } else { "" }
            )
        } else {
            "not reported".into()
        };
        verify.push_str(&format!(
            "<tr><td>Tests</td><td><code>{}</code> — {}{}</td></tr>",
            escape(if t.command.is_empty() {
                "—"
            } else {
                &t.command
            }),
            result,
            if t.notes.is_empty() {
                String::new()
            } else {
                format!("<br>{}", escape(&t.notes))
            }
        ));
        if !s.risk.is_empty() {
            verify.push_str(&format!(
                "<tr><td>Risk</td><td>{}{}</td></tr>",
                escape(&s.risk),
                if s.risk_notes.is_empty() {
                    String::new()
                } else {
                    format!(" — {}", escape(&s.risk_notes))
                }
            ));
        }
    } else {
        verify.push_str("<tr><td>Tests</td><td class=\"note\">no summary from the agent</td></tr>");
    }
    verify.push_str(&format!(
        "<tr><td>Tries</td><td>{}</td></tr><tr><td>Cost</td><td>${:.2} ({})</td></tr>",
        i.tries,
        i.cost_usd,
        match i.cost_source {
            CostSource::Provider => "provider usage",
            CostSource::Estimate => "token estimate",
        }
    ));
    if let Some(d) = i.diff
        && !d.base.is_empty()
    {
        verify.push_str(&format!(
            "<tr><td>Base</td><td><code>{}</code></td></tr>",
            escape(&d.base)
        ));
    }
    let failure = i
        .failure
        .filter(|f| !f.is_empty())
        .map(|f| format!("<div class=\"fail\">{}</div>", escape(f)))
        .unwrap_or_default();
    let status_class = status_label(i.status).to_ascii_lowercase();

    format!(
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>#{num} {title_e}</title><style>{CSS}</style></head><body>\
<div class=\"brand\"><span>Fondation · Fix report</span><span>{date}</span></div>\
<h1>#{num} {title_e}</h1>\
<div class=\"sub\">{repo}{branch}{pr}</div>\
<div class=\"kv\"><div><span>Status</span><b class=\"{status_class}\">{status}</b></div><div><span>Files</span>{files_fact}</div><div><span>Tests</span>{tests_fact}</div><div><span>Duration</span>{duration}</div></div>\
{failure}\
<h2>1. Cause</h2><p>{cause}</p>\
<h2>2. What changed</h2>{changed_section}\
<h2>3. Before / after</h2>{shots}\
<h2>4. Verification</h2><table class=\"verify\">{verify}</table>\
<div class=\"foot\"><span>{automation} · <a href=\"{url}\">{url_e}</a></span><span>Never merged automatically</span></div>\
</body></html>",
        num = i.number,
        title_e = escape(i.title),
        date = escape(i.generated_at),
        repo = escape(i.repo),
        status = status_label(i.status),
        duration = format_duration(i.duration_ms),
        automation = escape(i.automation_name),
        url = escape(i.url),
        url_e = escape(i.url),
    )
}

/// Pull request body: the report in Markdown, with the diagram as Mermaid.
pub fn pr_body(i: &ReportInput<'_>, report_location: &str) -> String {
    let mut out = format!(
        "Fixes #{} — prepared overnight by Fondation's **{}** automation.\n\n",
        i.number, i.automation_name
    );
    if let Some(s) = i.summary {
        out.push_str(&format!("### Cause\n{}\n\n", s.cause.trim()));
        if !s.changes.is_empty() {
            out.push_str("### What changed\n");
            for c in &s.changes {
                out.push_str(&format!("- `{}` — {}\n", c.file, c.what));
            }
            out.push('\n');
        }
        let nodes = diagram::nodes(Some(s), i.diff.map(|d| d.files.as_slice()).unwrap_or(&[]));
        let m = diagram::mermaid(&nodes);
        if !m.is_empty() {
            out.push_str(&format!("```mermaid\n{m}```\n\n"));
        }
        out.push_str(&format!(
            "### Verification\n- Tests: `{}` — {} passed, {} failed\n- Risk: {}{}\n",
            s.tests.command,
            s.tests.passed,
            s.tests.failed,
            s.risk,
            if s.risk_notes.trim().is_empty() {
                String::new()
            } else {
                format!(" — {}", s.risk_notes.trim())
            }
        ));
    }
    if let Some(d) = i.diff {
        out.push_str(&format!(
            "- Diff: {} files, +{} −{}\n",
            d.files.len(),
            d.added,
            d.removed
        ));
    }
    out.push_str(&format!(
        "- Tries: {} · duration {} · cost ${:.2}\n\n",
        i.tries,
        format_duration(i.duration_ms),
        i.cost_usd
    ));
    out.push_str(&format!(
        "📄 Full PDF report (cause, diagram, diff, before/after screenshots): {report_location}\n\n\
> Draft pull request opened by an automation. Review before merging; Fondation never merges.\n"
    ));
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::summary::{Change, FlowNode, SummaryStatus, TestResult};

    pub(crate) fn sample_summary() -> FixSummary {
        FixSummary {
            status: SummaryStatus::Fixed,
            cause: "The ring read the cached limits before the tunnel reconnected.".into(),
            changes: vec![Change {
                file: "UsageStore.swift".into(),
                what: "wait for connected".into(),
            }],
            tests: TestResult {
                command: "swift test".into(),
                passed: 312,
                failed: 0,
                total: 312,
                notes: String::new(),
            },
            risk: "low".into(),
            risk_notes: "only the reconnect path".into(),
            flow: vec![
                FlowNode {
                    label: "Relay tunnel".into(),
                    changed: false,
                    note: String::new(),
                },
                FlowNode {
                    label: "UsageStore".into(),
                    changed: true,
                    note: "waits for connected".into(),
                },
            ],
            ..FixSummary::default()
        }
    }

    #[test]
    fn report_has_every_section_and_facts() {
        let dir = tempfile::tempdir().unwrap();
        // A 1x1 PNG.
        let png = base64::engine::general_purpose::STANDARD
            .decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
            .unwrap();
        std::fs::write(dir.path().join("before-1.png"), &png).unwrap();
        std::fs::write(dir.path().join("after-1.png"), &png).unwrap();
        let (before, after) = collect_shots(dir.path());
        assert_eq!((before.len(), after.len()), (1, 1));
        let summary = sample_summary();
        let diff = DiffInfo {
            files: vec!["a/UsageStore.swift".into()],
            added: 38,
            removed: 11,
            stat: String::new(),
            excerpt: "--- a/x\n+++ b/x\n@@ -1 +1 @@\n- let a = 1\n+ guard ok else { return }\n"
                .into(),
            base: "main".into(),
        };
        let input = ReportInput {
            automation_name: "Nightly issue fixer",
            repo: "o/app",
            number: 212,
            title: "Usage ring shows 0% <after> reconnect",
            url: "https://github.com/o/app/issues/212",
            status: ItemStatus::Fixed,
            tries: 1,
            duration_ms: 18 * 60_000,
            cost_usd: 1.234,
            cost_source: CostSource::Provider,
            branch: Some("auto/212-usage-ring"),
            pr_url: Some("https://github.com/o/app/pull/231"),
            summary: Some(&summary),
            diff: Some(&diff),
            before: &before,
            after: &after,
            shots_note: None,
            failure: None,
            generated_at: "17 Dec 2026 · 02:14",
        };
        let h = html(&input);
        for needle in [
            "Fondation · Fix report",
            "#212 Usage ring shows 0% &lt;after&gt; reconnect",
            "auto/212-usage-ring",
            "draft PR <b>#231</b>",
            "1 (+38 −11)",
            "312 / 312",
            "18 min",
            "1. Cause",
            "2. What changed",
            "<svg",
            "class=\"p\">+ guard ok",
            "3. Before / after",
            "data:image/png;base64,",
            "4. Verification",
            "swift test",
            "$1.23 (provider usage)",
        ] {
            assert!(h.contains(needle), "missing {needle}");
        }
        let body = pr_body(&input, "Fondation › Automations › Reports");
        assert!(body.contains("Fixes #212"));
        assert!(body.contains("```mermaid"));
        assert!(body.contains("never merges"));
    }

    #[test]
    fn missing_data_still_shows_each_section_with_a_note() {
        let input = ReportInput {
            automation_name: "N",
            repo: "o/app",
            number: 3,
            title: "t",
            url: "u",
            status: ItemStatus::Failed,
            tries: 2,
            duration_ms: 5_000,
            cost_usd: 0.0,
            cost_source: CostSource::Estimate,
            branch: None,
            pr_url: None,
            summary: None,
            diff: None,
            before: &[],
            after: &[],
            shots_note: Some("this project has no UI"),
            failure: Some("gave up after 2 tries"),
            generated_at: "now",
        };
        let h = html(&input);
        assert!(h.contains("No screenshots: this project has no UI"));
        assert!(h.contains("gave up after 2 tries"));
        assert!(h.contains("The agent gave no cause."));
        assert!(h.contains("4. Verification"));
        assert_eq!(pr_number("https://github.com/o/a/pull/12"), Some("12"));
        assert_eq!(format_duration(5_000), "5 s");
        assert_eq!(format_duration(125 * 60_000), "2 h 05");
    }
}
