//! "What changed" diagram: a left-to-right flow of components, the changed ones in pink.
//! SVG for the report, Mermaid for the pull request body (GitHub renders it).

use crate::summary::{FixSummary, FlowNode};

const PINK: &str = "#db2777";
const PINK_BG: &str = "#fdf2f8";

/// The agent's `flow`, else one node per top-level folder touched (all changed).
pub fn nodes(summary: Option<&FixSummary>, files: &[String]) -> Vec<FlowNode> {
    if let Some(s) = summary {
        let flow: Vec<FlowNode> = s
            .flow
            .iter()
            .filter(|n| !n.label.trim().is_empty())
            .take(6)
            .cloned()
            .collect();
        if flow.len() >= 2 {
            return flow;
        }
    }
    let mut groups: Vec<String> = Vec::new();
    for f in files {
        let parts: Vec<&str> = f.split('/').collect();
        let g = match parts.len() {
            0 | 1 => f.clone(),
            2 => parts[0].to_string(),
            _ => format!("{}/{}", parts[0], parts[1]),
        };
        if !groups.contains(&g) {
            groups.push(g);
        }
    }
    groups
        .into_iter()
        .take(5)
        .map(|g| FlowNode {
            label: g,
            changed: true,
            note: String::new(),
        })
        .collect()
}

pub fn escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

/// Splits a label on spaces into at most two lines of about `width` characters.
fn wrap(label: &str, width: usize) -> Vec<String> {
    let mut lines: Vec<String> = vec![String::new()];
    for w in label.split_whitespace() {
        let cur = lines.last_mut().expect("one line");
        if !cur.is_empty() && cur.chars().count() + 1 + w.chars().count() > width {
            if lines.len() == 2 {
                let last = lines.last_mut().expect("two lines");
                last.push('…');
                break;
            }
            lines.push(w.to_string());
        } else {
            if !cur.is_empty() {
                cur.push(' ');
            }
            cur.push_str(w);
        }
    }
    lines
        .into_iter()
        .map(|l| {
            if l.chars().count() > width + 2 {
                l.chars().take(width).collect::<String>() + "…"
            } else {
                l
            }
        })
        .collect()
}

/// Standalone SVG (also inlined in the report). Empty string without nodes.
pub fn svg(nodes: &[FlowNode]) -> String {
    if nodes.is_empty() {
        return String::new();
    }
    let n = nodes.len() as f64;
    let width = 540.0;
    let gap = 26.0;
    let node_w = ((width - gap * (n - 1.0)) / n).min(150.0);
    let total = node_w * n + gap * (n - 1.0);
    let x0 = (width - total) / 2.0;
    let height = 72.0;
    let (y, h) = (8.0, 56.0);
    let chars = ((node_w - 12.0) / 6.2).max(6.0) as usize;
    // Notes are 9 pt: about 4.9 pt per character, two lines at most.
    let note_chars = ((node_w - 10.0) / 4.9).max(8.0) as usize;
    let mut out = format!(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {width} {height}\" width=\"{width}\" height=\"{height}\" font-family=\"-apple-system, Helvetica, Arial, sans-serif\">\
<defs><marker id=\"arr\" viewBox=\"0 0 10 10\" refX=\"9\" refY=\"5\" markerWidth=\"7\" markerHeight=\"7\" orient=\"auto\"><path d=\"M0,0 L10,5 L0,10 z\" fill=\"#9a9aa3\"/></marker></defs>"
    );
    for (i, node) in nodes.iter().enumerate() {
        let x = x0 + i as f64 * (node_w + gap);
        let (stroke, fill) = if node.changed {
            (PINK, PINK_BG)
        } else {
            ("#c7c7cf", "#ffffff")
        };
        out.push_str(&format!(
            "<rect x=\"{x:.1}\" y=\"{y}\" width=\"{node_w:.1}\" height=\"{h}\" rx=\"8\" fill=\"{fill}\" stroke=\"{stroke}\" stroke-width=\"1.5\"/>"
        ));
        let mut lines = wrap(&node.label, chars);
        let note = node.note.trim();
        if !note.is_empty() && lines.len() == 1 {
            lines.push(String::new());
        }
        let cx = x + node_w / 2.0;
        let label_lines = lines.iter().filter(|l| !l.is_empty()).count() as f64;
        let note_lines: Vec<String> = if note.is_empty() {
            vec![]
        } else {
            wrap(note, note_chars).into_iter().take(2).collect()
        };
        let block = label_lines * 13.0 + note_lines.len() as f64 * 11.0;
        let mut ty = y + h / 2.0 - block / 2.0 + 10.0;
        for l in lines.iter().filter(|l| !l.is_empty()) {
            out.push_str(&format!(
                "<text x=\"{cx:.1}\" y=\"{ty:.1}\" text-anchor=\"middle\" font-size=\"11\" font-weight=\"{}\" fill=\"#1a1a1e\">{}</text>",
                if node.changed { 600 } else { 500 },
                escape(l)
            ));
            ty += 13.0;
        }
        for l in &note_lines {
            out.push_str(&format!(
                "<text x=\"{cx:.1}\" y=\"{ty:.1}\" text-anchor=\"middle\" font-size=\"9\" fill=\"#6b6b75\">{}</text>",
                escape(l)
            ));
            ty += 11.0;
        }
        if i + 1 < nodes.len() {
            let ax = x + node_w + 3.0;
            let my = y + h / 2.0;
            out.push_str(&format!(
                "<line x1=\"{ax:.1}\" y1=\"{my}\" x2=\"{:.1}\" y2=\"{my}\" stroke=\"#9a9aa3\" stroke-width=\"1.4\" marker-end=\"url(#arr)\"/>",
                ax + gap - 6.0
            ));
        }
    }
    out.push_str("</svg>");
    out
}

/// Mermaid flowchart for the pull request body.
pub fn mermaid(nodes: &[FlowNode]) -> String {
    if nodes.is_empty() {
        return String::new();
    }
    let mut out = String::from("flowchart LR\n");
    for (i, n) in nodes.iter().enumerate() {
        let label = n.label.replace('"', "'");
        let label = if n.note.trim().is_empty() {
            label
        } else {
            format!("{label}<br/><small>{}</small>", n.note.replace('"', "'"))
        };
        out.push_str(&format!("  n{i}[\"{label}\"]\n"));
    }
    let chain: Vec<String> = (0..nodes.len()).map(|i| format!("n{i}")).collect();
    out.push_str(&format!("  {}\n", chain.join(" --> ")));
    for (i, n) in nodes.iter().enumerate() {
        if n.changed {
            out.push_str(&format!("  style n{i} fill:{PINK_BG},stroke:{PINK}\n"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn node(l: &str, c: bool) -> FlowNode {
        FlowNode {
            label: l.into(),
            changed: c,
            note: String::new(),
        }
    }

    #[test]
    fn falls_back_to_touched_folders() {
        let n = nodes(
            None,
            &[
                "crates/a/src/x.rs".into(),
                "crates/a/src/y.rs".into(),
                "README.md".into(),
            ],
        );
        let labels: Vec<_> = n.iter().map(|n| n.label.as_str()).collect();
        assert_eq!(labels, ["crates/a", "README.md"]);
    }

    #[test]
    fn svg_marks_changed_nodes_and_escapes() {
        let s = svg(&[node("A <b>", false), node("Store", true)]);
        assert!(s.starts_with("<svg"));
        assert!(s.contains("A &lt;b&gt;"));
        assert!(s.contains(PINK));
        assert!(s.contains("marker-end"));
        let m = mermaid(&[node("A", false), node("B", true)]);
        assert!(m.contains("n0 --> n1"));
        assert!(m.contains("style n1"));
    }

    #[test]
    fn long_labels_wrap_to_two_lines() {
        let w = wrap("a very long component name that keeps going", 12);
        assert_eq!(w.len(), 2);
        assert!(w[1].ends_with('…'));
    }
}
