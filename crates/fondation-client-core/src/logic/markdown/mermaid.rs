//! Flowcharts of a ```` ```mermaid ```` block (`MarkdownExtras.swift`): parse, ranks and places.
//! Other diagrams are not supported and say why.

use std::collections::{HashMap, HashSet};

use crate::logic::swift_text::{is_newline, is_number, trim};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MermaidShape {
    /// Corner radius 4.
    Rect,
    /// A capsule.
    Round,
    Diamond,
    /// An ellipse.
    Circle,
}

/// A node with its place in the drawing.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MermaidNode {
    pub id: String,
    pub label: String,
    pub shape: MermaidShape,
    pub rank: u32,
    pub slot: u32,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MermaidEdge {
    pub from: String,
    pub to: String,
    pub label: Option<String>,
    pub dashed: bool,
    pub arrow: bool,
    pub x1: f64,
    pub y1: f64,
    pub x2: f64,
    pub y2: f64,
    /// An edge to an earlier rank is a curve on the side: its two control points.
    pub curve: Option<MermaidCurve>,
    pub label_x: f64,
    pub label_y: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MermaidCurve {
    pub x1: f64,
    pub y1: f64,
    pub x2: f64,
    pub y2: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MermaidDiagram {
    pub horizontal: bool,
    pub width: f64,
    pub height: f64,
    pub nodes: Vec<MermaidNode>,
    pub edges: Vec<MermaidEdge>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum MermaidResult {
    Diagram {
        diagram: MermaidDiagram,
    },
    /// `reason` reads "the diagram is empty".
    Failed {
        reason: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Node {
    pub id: String,
    pub label: String,
    pub shape: MermaidShape,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Edge {
    /// Places of the two nodes in `Graph.nodes`.
    pub from: usize,
    pub to: usize,
    pub label: Option<String>,
    pub dashed: bool,
    pub arrow: bool,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Graph {
    pub horizontal: bool,
    pub nodes: Vec<Node>,
    pub edges: Vec<Edge>,
}

/// Tried in this order at each place.
const ARROWS: [&str; 6] = ["-.->", "==>", "-->", "---", "-.-", "->"];

/// Reads and lays out a flowchart.
#[uniffi::export]
pub fn mermaid_diagram(source: String) -> MermaidResult {
    match parse(&source) {
        Some(graph) => MermaidResult::Diagram {
            diagram: place(&graph),
        },
        None => MermaidResult::Failed {
            reason: failure_reason(&source),
        },
    }
}

fn is_comment(line: &str) -> bool {
    line.is_empty() || line.starts_with("%%")
}

pub(crate) fn failure_reason(source: &str) -> String {
    let mut lines = source.split(is_newline).map(trim);
    let Some(head) = lines.find(|l| !is_comment(l)) else {
        return "the diagram is empty".into();
    };
    let kind = head.split(' ').next().unwrap_or("");
    if matches!(kind.to_lowercase().as_str(), "graph" | "flowchart") {
        "no nodes were found".into()
    } else {
        format!("{kind} diagrams are not supported here")
    }
}

pub(crate) fn parse(source: &str) -> Option<Graph> {
    let lines = source.split(|c| is_newline(c) || c == ';').map(trim);
    let mut lines = lines.filter(|l| !is_comment(l));
    let mut head = lines.next()?.split(' ').filter(|w| !w.is_empty());
    let kind = head.next()?.to_lowercase();
    if kind != "graph" && kind != "flowchart" {
        return None;
    }
    let direction = head.next().unwrap_or("TD").to_uppercase();
    let mut graph = Graph {
        horizontal: direction == "LR" || direction == "RL",
        ..Default::default()
    };
    let mut places = HashMap::new();
    for line in lines.filter(|l| !is_skipped(l)) {
        parse_line(line, &mut graph, &mut places)?;
    }
    (!graph.nodes.is_empty()).then_some(graph)
}

fn is_skipped(line: &str) -> bool {
    let low = line.to_lowercase();
    let prefixes = [
        "subgraph",
        "classdef",
        "class ",
        "style ",
        "linkstyle",
        "click ",
    ];
    low == "end" || prefixes.iter().any(|p| low.starts_with(p))
}

/// Nodes and arrows of one line; none when the line cannot be read, which fails the diagram.
fn parse_line(line: &str, graph: &mut Graph, places: &mut HashMap<String, usize>) -> Option<()> {
    let mut rest = line;
    let mut from: Option<usize> = None;
    let mut pending: Option<(Option<String>, &str)> = None;
    while !rest.is_empty() {
        let arrow = next_arrow(rest);
        let token = trim(arrow.map_or(rest, |(at, _)| &rest[..at]));
        match ensure(token, graph, places) {
            Some(to) => {
                if let (Some(from), Some((label, arrow))) = (from, pending.take()) {
                    graph.edges.push(Edge {
                        from,
                        to,
                        label,
                        dashed: arrow.contains('.'),
                        arrow: arrow.ends_with('>'),
                    });
                }
                from = Some(to);
            }
            None if arrow.is_none() && !token.is_empty() => return None,
            None => {}
        }
        let Some((at, arrow)) = arrow else { break };
        rest = trim(&rest[at + arrow.len()..]);
        let mut label = None;
        if let Some((text, after)) = rest.strip_prefix('|').and_then(|r| r.split_once('|')) {
            label = Some(text.to_string());
            rest = trim(after);
        }
        pending = Some((label, arrow));
    }
    Some(())
}

/// The next arrow outside the brackets of a label.
fn next_arrow(s: &str) -> Option<(usize, &'static str)> {
    let mut depth = 0_u32;
    for (at, c) in s.char_indices() {
        match c {
            '[' | '(' | '{' => depth += 1,
            ']' | ')' | '}' => depth = depth.saturating_sub(1),
            _ => {}
        }
        if depth == 0
            && let Some(arrow) = ARROWS.iter().find(|a| s[at..].starts_with(**a))
        {
            return Some((at, arrow));
        }
    }
    None
}

/// Adds the node of a token, or gives it its new label.
fn ensure(token: &str, graph: &mut Graph, places: &mut HashMap<String, usize>) -> Option<usize> {
    let (id, label, shape) = node_token(token);
    if id.is_empty() {
        return None;
    }
    if let Some(&at) = places.get(id) {
        if let Some(label) = label {
            graph.nodes[at].label = label.into();
            graph.nodes[at].shape = shape;
        }
        return Some(at);
    }
    let at = graph.nodes.len();
    places.insert(id.to_string(), at);
    graph.nodes.push(Node {
        id: id.into(),
        label: label.unwrap_or(id).into(),
        shape,
    });
    Some(at)
}

fn node_token(token: &str) -> (&str, Option<&str>, MermaidShape) {
    let forms = [
        ("((", "))", MermaidShape::Circle),
        ("([", "])", MermaidShape::Round),
        ("[", "]", MermaidShape::Rect),
        ("(", ")", MermaidShape::Round),
        ("{", "}", MermaidShape::Diamond),
    ];
    for (open, close, shape) in forms {
        let Some((id, label)) = token.split_once(open) else {
            continue;
        };
        if let Some(label) = label.strip_suffix(close) {
            let inner = label.strip_prefix('"').and_then(|l| l.strip_suffix('"'));
            return (trim(id), Some(inner.unwrap_or(label)), shape);
        }
    }
    let is_id = |c: char| c.is_alphabetic() || is_number(c) || matches!(c, '_' | '-');
    let id = if token.chars().all(is_id) { token } else { "" };
    (id, None, MermaidShape::Rect)
}

/// Rank (longest path, edges that close a cycle left out) and slot in the rank of each node.
pub(crate) fn layout(graph: &Graph) -> Vec<(u32, u32)> {
    let n = graph.nodes.len();
    let back = back_edges(graph);
    let mut rank = vec![0_u32; n];
    for _ in 0..n {
        let mut changed = false;
        for (i, e) in graph.edges.iter().enumerate() {
            if e.from != e.to && !back.contains(&i) && rank[e.from] + 1 > rank[e.to] {
                rank[e.to] = rank[e.from] + 1;
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }
    let mut slots: HashMap<u32, u32> = HashMap::new();
    let place = |r: u32| {
        let slot = slots.entry(r).or_default();
        *slot += 1;
        (r, *slot - 1)
    };
    rank.into_iter().map(place).collect()
}

/// Edges to a node still open in a depth first walk, in the order of the text.
fn back_edges(graph: &Graph) -> HashSet<usize> {
    let mut leaving: Vec<Vec<usize>> = vec![Vec::new(); graph.nodes.len()];
    for (i, e) in graph.edges.iter().enumerate() {
        leaving[e.from].push(i);
    }
    let mut back = HashSet::new();
    let mut state = vec![0_u8; graph.nodes.len()];
    for start in 0..graph.nodes.len() {
        if state[start] != 0 {
            continue;
        }
        state[start] = 1;
        // A stack of its own: a long chain must not overflow the one of the thread.
        let mut stack = vec![(start, 0)];
        while let Some((node, next)) = stack.last_mut() {
            let Some(&edge) = leaving[*node].get(*next) else {
                state[*node] = 2;
                stack.pop();
                continue;
            };
            *next += 1;
            let to = graph.edges[edge].to;
            match state[to] {
                0 => {
                    state[to] = 1;
                    stack.push((to, 0));
                }
                1 => {
                    back.insert(edge);
                }
                _ => {}
            }
        }
    }
    back
}

const NODE_W: f64 = 132.0;
const NODE_H: f64 = 40.0;
const GAP_MAIN: f64 = 56.0;
const GAP_CROSS: f64 = 28.0;
/// How far the curve of a back edge goes out.
const BULGE: f64 = 46.0;

/// `MermaidDiagramView`: node boxes, edge ends and label places.
fn place(graph: &Graph) -> MermaidDiagram {
    let layout = layout(graph);
    let mut per_rank: HashMap<u32, u32> = HashMap::new();
    for (rank, _) in &layout {
        *per_rank.entry(*rank).or_default() += 1;
    }
    let widest = f64::from(per_rank.values().copied().max().unwrap_or(1));
    let h = graph.horizontal;
    let node = |(n, &(rank, slot)): (&Node, &(u32, u32))| {
        let cross = f64::from(slot) + (widest - f64::from(per_rank[&rank])) / 2.0;
        let rank_at = f64::from(rank);
        let (x, y) = if h {
            (rank_at * (NODE_W + GAP_MAIN), cross * (NODE_H + GAP_CROSS))
        } else {
            (cross * (NODE_W + GAP_CROSS), rank_at * (NODE_H + GAP_MAIN))
        };
        MermaidNode {
            id: n.id.clone(),
            label: n.label.clone(),
            shape: n.shape,
            rank,
            slot,
            x,
            y,
            width: NODE_W,
            height: NODE_H,
        }
    };
    let nodes: Vec<MermaidNode> = graph.nodes.iter().zip(&layout).map(node).collect();
    let edges: Vec<MermaidEdge> = graph
        .edges
        .iter()
        .map(|e| place_edge(e, &nodes[e.from], &nodes[e.to], h))
        .collect();
    let has_back = edges.iter().any(|e| e.curve.is_some());
    let right = nodes.iter().map(|n| n.x + n.width).fold(0.0, f64::max);
    let bottom = nodes.iter().map(|n| n.y + n.height).fold(0.0, f64::max);
    MermaidDiagram {
        horizontal: h,
        width: right + 2.0 + if has_back && !h { 60.0 } else { 0.0 },
        height: bottom + 2.0 + if has_back && h { 50.0 } else { 0.0 },
        nodes,
        edges,
    }
}

fn place_edge(e: &Edge, a: &MermaidNode, b: &MermaidNode, horizontal: bool) -> MermaidEdge {
    let mid = |n: &MermaidNode| (n.x + n.width / 2.0, n.y + n.height / 2.0);
    let end = |n: &MermaidNode| (n.x + n.width, n.y + n.height);
    let back = if horizontal { b.x < a.x } else { b.y < a.y };
    let (from, to, curve, label) = match (back, horizontal) {
        (false, true) => ((end(a).0, mid(a).1), (b.x, mid(b).1), None, None),
        (false, false) => ((mid(a).0, end(a).1), (mid(b).0, b.y), None, None),
        (true, _) => {
            let (from, to, out) = if horizontal {
                ((mid(a).0, end(a).1), (mid(b).0, end(b).1), (0.0, BULGE))
            } else {
                ((end(a).0, mid(a).1), (end(b).0, mid(b).1), (BULGE, 0.0))
            };
            let curve = MermaidCurve {
                x1: from.0 + out.0,
                y1: from.1 + out.1,
                x2: to.0 + out.0,
                y2: to.1 + out.1,
            };
            let label = if horizontal {
                ((mid(a).0 + mid(b).0) / 2.0, end(a).1.max(end(b).1) + 30.0)
            } else {
                (end(a).0.max(end(b).0) + 30.0, (mid(a).1 + mid(b).1) / 2.0)
            };
            (from, to, Some(curve), Some(label))
        }
    };
    let middle = ((from.0 + to.0) / 2.0, (from.1 + to.1) / 2.0);
    let label_at = label.unwrap_or(middle);
    MermaidEdge {
        from: a.id.clone(),
        to: b.id.clone(),
        label: e.label.clone().filter(|l| !l.is_empty()),
        dashed: e.dashed,
        arrow: e.arrow,
        x1: from.0,
        y1: from.1,
        x2: to.0,
        y2: to.1,
        curve,
        label_x: label_at.0,
        label_y: label_at.1,
    }
}
