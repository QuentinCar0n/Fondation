//! The map of the links between machines, and the sheet that links several at once
//! (`EnvironmentLinkMap.swift`). A machine keeps the links that start from it: those of this
//! machine come from `/api/peers`, those of the others through it.

use std::collections::{HashMap, HashSet};

use fondation_protocol::PeerLink;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::logic::plan::{CallPlan, body_or_http, counted, is_ok, read, segment};
use crate::logic::swift_text::trim;

/// What an agent may do through a link, the weakest first.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MapAccessLevel {
    pub id: String,
    pub label: String,
    pub detail: String,
}

const ACCESS: [(&str, &str, &str); 5] = [
    (
        "read-only",
        "Read only",
        "Reads threads and files. Changes nothing.",
    ),
    (
        "approval-required",
        "Ask first",
        "Asks before running commands or editing files.",
    ),
    (
        "auto-accept-edits",
        "Accept edits",
        "Edits files on its own, asks before commands.",
    ),
    ("auto", "Auto", "Works on its own within its sandbox."),
    (
        "full-access",
        "Full access",
        "Runs commands and edits files without asking",
    ),
];

#[uniffi::export]
pub fn map_access_levels() -> Vec<MapAccessLevel> {
    let one = |(id, label, detail): (&str, &str, &str)| MapAccessLevel {
        id: id.into(),
        label: label.into(),
        detail: detail.into(),
    };
    ACCESS.into_iter().map(one).collect()
}

/// An access nobody wrote down is a full one.
fn access_label(access: Option<&str>) -> String {
    let known = ACCESS.iter().find(|a| Some(a.0) == access);
    known.map_or("Full access", |a| a.1).into()
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct MapMachineLink {
    pub environment_id: String,
    pub name: String,
    pub endpoint: String,
    pub access: Option<String>,
}

/// The links a linked machine holds itself.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MachineLinks {
    Loading,
    Loaded { links: Vec<MapMachineLink> },
    NotConnected,
    Failed { why: String },
}

#[uniffi::export]
pub fn machine_links_plan(environment_id: String) -> CallPlan {
    CallPlan::get(format!("/api/peers/{}/links", segment(&environment_id)))
}

/// The answer of `machine_links_plan`.
#[uniffi::export]
pub fn machine_links(status: u16, body: String) -> MachineLinks {
    #[derive(Deserialize)]
    struct Page {
        links: Vec<MapMachineLink>,
    }
    match status {
        0 | 404 | 502 => MachineLinks::NotConnected,
        200 => match read::<Page>(&body) {
            Ok(p) => MachineLinks::Loaded { links: p.links },
            Err(_) => MachineLinks::Failed { why: body },
        },
        _ => MachineLinks::Failed {
            why: body_or_http(status, &body),
        },
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LinkNodeKind {
    /// This machine.
    This,
    /// One it links to.
    Peer,
    /// One that only another machine links to.
    Target,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkNode {
    pub id: String,
    pub name: String,
    pub kind: LinkNodeKind,
    pub status: String,
    /// Under the name on the map.
    pub subtitle: String,
    pub endpoint: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkEdge {
    pub from: String,
    pub to: String,
    pub access: Option<String>,
    pub access_label: String,
    /// The other way exists too: the two arrows bend.
    pub both_ways: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct LinkMapInput {
    pub my_id: String,
    /// Empty: `this_machine`.
    pub my_name: String,
    /// "This PC", "This Mac".
    pub this_machine: String,
    pub my_endpoint: String,
    pub connected: bool,
    /// `GET /api/peers`.
    pub peers_json: String,
    /// Names given on this device, by id.
    pub names: HashMap<String, String>,
    pub links: HashMap<String, MachineLinks>,
    /// `relay` of `GET /api/cloud/status`; none until it is read.
    pub relay: Option<String>,
    /// The column of linked machines shows them all.
    pub expanded: bool,
}

/// The card in the place of the machines that are folded.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkCluster {
    pub ids: Vec<String>,
    /// "+4".
    pub label: String,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkMap {
    /// This machine first, then the linked ones, then the others.
    pub nodes: Vec<LinkNode>,
    pub edges: Vec<LinkEdge>,
    /// Linked machines drawn one by one.
    pub shown_peers: Vec<String>,
    pub cluster: Option<LinkCluster>,
    /// More than eight linked machines: the column folds to six.
    pub can_fold: bool,
    /// "3 machines, 4 links".
    pub summary: String,
}

const FOLD_AT: usize = 8;
const FOLDED: usize = 6;

fn peers(json: &str) -> Vec<PeerLink> {
    serde_json::from_str(json).unwrap_or_default()
}

#[uniffi::export]
pub fn link_map(input: LinkMapInput) -> LinkMap {
    let peers = peers(&input.peers_json);
    let me = &input.my_id;
    let mut edges: Vec<(String, String, Option<String>)> = Vec::new();
    let mut targets: Vec<MapMachineLink> = Vec::new();
    let mut known: HashSet<&str> = peers.iter().map(|p| p.environment_id.as_str()).collect();
    known.insert(me);
    for p in &peers {
        edges.push((me.clone(), p.environment_id.clone(), None));
    }
    for p in &peers {
        let Some(MachineLinks::Loaded { links }) = input.links.get(&p.environment_id) else {
            continue;
        };
        for l in links {
            let to = l.environment_id.clone();
            edges.push((p.environment_id.clone(), to, l.access.clone()));
            if known.insert(&l.environment_id) {
                targets.push(l.clone());
            }
        }
    }
    let into = |id: &str| edges.iter().filter(|e| e.1 == id).count();
    let my_name = if input.my_name.is_empty() {
        &input.this_machine
    } else {
        &input.my_name
    };
    let mut nodes = vec![LinkNode {
        id: me.clone(),
        name: my_name.clone(),
        kind: LinkNodeKind::This,
        status: if input.connected { "In use" } else { "Offline" }.into(),
        subtitle: match input.relay.as_deref() {
            None => "Checking relay status…",
            Some("online") => "This device · Relay online",
            Some(_) => "This device",
        }
        .into(),
        endpoint: input.my_endpoint.clone(),
    }];
    nodes.extend(peers.iter().map(|p| {
        let id = &p.environment_id;
        let status = match p.status.as_str() {
            "connected" => "In use",
            "paired" => "Standby",
            _ => "Offline",
        };
        let n = into(id);
        LinkNode {
            id: id.clone(),
            name: input.names.get(id).unwrap_or(&p.name).clone(),
            kind: LinkNodeKind::Peer,
            subtitle: match input.links.get(id) {
                Some(MachineLinks::NotConnected) => "Not connected".into(),
                _ => format!("{status} · {} in", counted(n, "link", "links")),
            },
            status: status.into(),
            endpoint: p.endpoint.clone(),
        }
    }));
    nodes.extend(targets.into_iter().map(|l| {
        let status = "Known only through a link";
        LinkNode {
            id: l.environment_id,
            name: l.name,
            kind: LinkNodeKind::Target,
            status: status.into(),
            subtitle: status.into(),
            endpoint: l.endpoint,
        }
    }));
    let can_fold = peers.len() > FOLD_AT;
    let shown = match can_fold && !input.expanded {
        true => FOLDED,
        false => peers.len(),
    };
    let hidden: Vec<&LinkNode> = nodes[1 + shown..1 + peers.len()].iter().collect();
    let cluster = hidden.first().zip(hidden.last()).map(|(first, last)| {
        let used = hidden.iter().filter(|n| n.status == "In use").count();
        let n = hidden.len();
        LinkCluster {
            ids: hidden.iter().map(|n| n.id.clone()).collect(),
            label: format!("+{n}"),
            spoken: format!(
                "{}–{}, {n} machines linked from {my_name}. {used} in use.",
                first.name, last.name
            ),
        }
    });
    let both = |a: &str, b: &str| edges.iter().any(|e| e.0 == b && e.1 == a);
    LinkMap {
        summary: format!(
            "{}, {}",
            counted(nodes.len(), "machine", "machines"),
            counted(edges.len(), "link", "links")
        ),
        shown_peers: peers[..shown]
            .iter()
            .map(|p| p.environment_id.clone())
            .collect(),
        cluster,
        can_fold,
        edges: edges
            .iter()
            .map(|(from, to, access)| LinkEdge {
                both_ways: both(from, to),
                from: from.clone(),
                to: to.clone(),
                access_label: access_label(access.as_deref()),
                access: access.clone(),
            })
            .collect(),
        nodes,
    }
}

/// The texts of the machine that is chosen.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkNodeDetails {
    /// "Links to 2 machines"; none when the machine does not say.
    pub outgoing_title: Option<String>,
    pub outgoing: Vec<LinkEdge>,
    pub incoming_title: String,
    pub incoming: Vec<LinkEdge>,
    /// The sentence over the lists.
    pub note: Option<String>,
    /// The links between this machine and the chosen one, each with "Forget".
    pub links: Vec<LinkEdge>,
    /// "Two links, one each way."
    pub links_note: Option<String>,
    pub can_link_back: bool,
}

#[uniffi::export]
pub fn link_node_details(
    map: LinkMap,
    id: String,
    links: Option<MachineLinks>,
) -> Option<LinkNodeDetails> {
    let node = map.nodes.iter().find(|n| n.id == id)?;
    let me = &map.nodes[0].id;
    let of = |f: &dyn Fn(&LinkEdge) -> bool| -> Vec<LinkEdge> {
        map.edges.iter().filter(|e| f(e)).cloned().collect()
    };
    let (outgoing, incoming) = (of(&|e| e.from == id), of(&|e| e.to == id));
    let machines = |n: usize| counted(n, "machine", "machines");
    let out_title = match outgoing.len() {
        0 => "Links to no one".into(),
        n => format!("Links to {}", machines(n)),
    };
    let incoming_title = match incoming.len() {
        0 => "No known machine links here".into(),
        n => format!("Linked from {}", machines(n)),
    };
    const HIDDEN: &str = "Not connected, so its links are not shown.";
    let links = links.unwrap_or(MachineLinks::Loading);
    let loaded = matches!(links, MachineLinks::Loaded { .. });
    let (note, outgoing_title, own) = match node.kind {
        LinkNodeKind::This => (
            Some("Each line from here is a saved route to an environment.".into()),
            Some(out_title),
            vec![],
        ),
        LinkNodeKind::Target => (Some(HIDDEN.into()), None, incoming.clone()),
        LinkNodeKind::Peer => (
            match &links {
                MachineLinks::Loading => Some("Loading links…".into()),
                MachineLinks::NotConnected => Some(HIDDEN.into()),
                MachineLinks::Failed { why } => Some(format!(
                    "Could not load the links {} holds: {why}",
                    node.name
                )),
                MachineLinks::Loaded { .. } => None,
            },
            loaded.then_some(out_title),
            of(&|e| (e.from == *me && e.to == id) || (e.from == id && e.to == *me)),
        ),
    };
    let peer = node.kind == LinkNodeKind::Peer;
    Some(LinkNodeDetails {
        links_note: (peer && own.len() > 1).then(|| "Two links, one each way.".into()),
        can_link_back: peer && own.len() == 1 && links != MachineLinks::NotConnected,
        links: own,
        note,
        outgoing_title,
        outgoing,
        incoming_title,
        incoming,
    })
}

// ---- Link several ----

/// What happened to a machine of the sheet.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum LinkOutcome {
    /// `back_failure`: it could not link back.
    Linked {
        back_failure: Option<String>,
    },
    Failed {
        why: String,
    },
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct MapLinkSheetInput {
    pub map: LinkMap,
    /// The machine that links; none: this one.
    pub source: Option<String>,
    /// Machines chosen on the map; empty: all are offered.
    pub preset: Vec<String>,
    pub selected: Vec<String>,
    pub outcomes: HashMap<String, LinkOutcome>,
    /// Being linked now.
    pub linking: Vec<String>,
    pub also_back: bool,
    pub busy: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MapLinkSheetRow {
    pub id: String,
    pub name: String,
    pub is_this: bool,
    pub selected: bool,
    pub done: bool,
    /// "Linking…", "Linked both ways", "Failed"; empty.
    pub status: String,
    /// In red under the name.
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MapLinkSheet {
    pub title: String,
    pub source_name: String,
    pub rows: Vec<MapLinkSheetRow>,
    /// In the place of the rows.
    pub empty: Option<String>,
    /// Under the rows: pairing codes, links that exist, the code that is passed on.
    pub notes: Vec<String>,
    /// How a run ended.
    pub summary: Option<String>,
    /// "Select none" instead of "Select all".
    pub all_selected: bool,
    pub can_select: bool,
    /// Machines the button links.
    pub chosen: Vec<String>,
    pub button: String,
    pub shows_button: bool,
    pub offers_back: bool,
    /// The address of this machine is needed.
    pub needs_address: bool,
}

#[uniffi::export]
pub fn map_link_sheet(input: MapLinkSheetInput) -> MapLinkSheet {
    let nodes = &input.map.nodes;
    let me = &nodes[0];
    let source_id = input.source.as_ref().unwrap_or(&me.id);
    let source = nodes.iter().find(|n| n.id == *source_id).unwrap_or(me);
    let candidates: Vec<&LinkNode> = nodes
        .iter()
        .filter(|n| n.id != source.id && n.kind != LinkNodeKind::Target)
        .filter(|n| input.preset.is_empty() || input.preset.contains(&n.id))
        .collect();
    let linked: HashSet<&str> = input
        .map
        .edges
        .iter()
        .filter(|e| e.from == source.id)
        .map(|e| e.to.as_str())
        .collect();
    let done = |id: &str| matches!(input.outcomes.get(id), Some(LinkOutcome::Linked { .. }));
    let row = |n: &&LinkNode| {
        let outcome = input.outcomes.get(&n.id);
        MapLinkSheetRow {
            id: n.id.clone(),
            name: n.name.clone(),
            is_this: n.kind == LinkNodeKind::This,
            done: done(&n.id),
            selected: input.selected.contains(&n.id) && !done(&n.id),
            status: match outcome {
                _ if input.linking.contains(&n.id) => "Linking…",
                Some(LinkOutcome::Linked { .. }) if !input.also_back => "Linked",
                Some(LinkOutcome::Linked { back_failure: None }) => "Linked both ways",
                Some(LinkOutcome::Linked { .. }) => "Linked one way",
                Some(LinkOutcome::Failed { .. }) => "Failed",
                None if linked.contains(n.id.as_str()) => "Linked",
                None => "",
            }
            .into(),
            error: match outcome {
                Some(LinkOutcome::Failed { why }) => Some(why.clone()),
                Some(LinkOutcome::Linked {
                    back_failure: Some(why),
                }) => Some(format!("Could not link back: {why}")),
                _ => None,
            },
        }
    };
    let rows: Vec<MapLinkSheetRow> = candidates.iter().map(row).collect();
    let chosen: Vec<String> = rows
        .iter()
        .filter(|r| r.selected)
        .map(|r| r.id.clone())
        .collect();
    let selectable = rows.iter().filter(|r| !r.done).count();

    let mut notes = Vec::new();
    let unlisted = nodes
        .iter()
        .filter(|n| n.kind == LinkNodeKind::Target)
        .count();
    match unlisted {
        _ if !input.preset.is_empty() => {}
        0 => {}
        1 => notes.push("1 machine needs a pairing code, so it is not listed.".into()),
        n => notes.push(format!(
            "{n} machines need a pairing code, so they are not listed."
        )),
    }
    if chosen.iter().any(|id| linked.contains(id.as_str())) {
        notes.push("Already linked. Linking again renews it with the access you pick.".into());
    }
    let via = candidates
        .iter()
        .find(|n| n.kind == LinkNodeKind::Peer && chosen.contains(&n.id))
        .filter(|_| input.source.is_some());
    if let Some(target) = via {
        let edges = &input.map.edges;
        let mine = edges.iter().find(|e| e.from == me.id && e.to == target.id);
        let access = mine.and_then(|e| e.access.as_deref());
        if access.unwrap_or("full-access") == "full-access" {
            notes.push(format!(
                "{} links to {} at full access, so it gets the pairing code. No code to paste.",
                me.name, target.name
            ));
        }
    }
    let summary = (!input.outcomes.is_empty() && !input.busy).then(|| summary(&input.outcomes));
    let from_this = input.source.is_none();
    MapLinkSheet {
        title: match candidates[..] {
            [one] if input.preset.len() == 1 => format!("Link {} to {}", source.name, one.name),
            _ => format!("Link several machines from {}", source.name),
        },
        source_name: source.name.clone(),
        empty: candidates
            .is_empty()
            .then(|| match input.preset.is_empty() {
                true => {
                    "This app knows no other machines. Add them under Environments first.".into()
                }
                false => NOT_CONNECTED.into(),
            }),
        notes,
        summary,
        all_selected: selectable > 0 && chosen.len() == selectable,
        can_select: !input.busy && selectable > 0,
        button: match chosen.len() {
            _ if input.busy => "Linking…".into(),
            1 => "Link 1 machine".into(),
            n => format!("Link {n} machines"),
        },
        shows_button: input.busy || input.outcomes.is_empty() || !chosen.is_empty(),
        offers_back: !from_this || candidates.iter().any(|n| n.kind == LinkNodeKind::Peer),
        needs_address: match from_this {
            true => input.also_back,
            false => input.selected.contains(&me.id),
        },
        rows,
        chosen,
    }
}

const NOT_CONNECTED: &str = "This app is not connected to any of the machines you picked.";

fn summary(outcomes: &HashMap<String, LinkOutcome>) -> String {
    let count = |f: fn(&LinkOutcome) -> bool| outcomes.values().filter(|o| f(o)).count();
    let linked = count(|o| matches!(o, LinkOutcome::Linked { .. }));
    let one_way = count(|o| {
        matches!(
            o,
            LinkOutcome::Linked {
                back_failure: Some(_)
            }
        )
    });
    let total = outcomes.len();
    let head = if linked == total {
        format!("Linked {}.", counted(linked, "machine", "machines"))
    } else {
        format!(
            "Linked {linked} of {total}. The ones that failed stay selected, so you can try them again."
        )
    };
    match one_way {
        0 => head,
        n => format!(
            "{head} {} could not link back.",
            counted(n, "machine", "machines")
        ),
    }
}

/// The address this machine gives to the others: its Tailscale one, else its name. `bonjour`: a
/// name of the local network ends with `.local`.
#[uniffi::export]
pub fn my_link_address(
    tailscale_ip: Option<String>,
    host_name: String,
    port: u16,
    bonjour: bool,
) -> String {
    let host = match tailscale_ip.filter(|ip| !ip.is_empty()) {
        Some(ip) => ip,
        None if bonjour && !host_name.ends_with(".local") => format!("{host_name}.local"),
        None => host_name,
    };
    format!("http://{host}:{port}")
}

/// Who links whom.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkRequest {
    /// The machine that links; none: this one.
    pub source: Option<String>,
    /// None: this machine, at `address`.
    pub target: Option<String>,
    pub access: String,
    pub address: String,
    pub my_name: String,
}

/// The call that makes or renews a link; none: this machine cannot link the target, show
/// `link_not_connected`. A link of this machine to a peer is written again with a new access.
#[uniffi::export]
pub fn map_link_plan(request: LinkRequest, peers_json: String, now_ms: i64) -> Option<CallPlan> {
    let r = request;
    let Some(source) = r.source else {
        let id = r.target?;
        let p = peers(&peers_json)
            .into_iter()
            .find(|p| p.environment_id == id)?;
        let body = json!({ "environment_id": p.environment_id, "name": p.name,
            "endpoint": p.endpoint, "host_pubkey_b64": p.host_pubkey_b64, "status": p.status,
            "linked_at_ms": now_ms, "access": r.access });
        return Some(CallPlan::post("/api/peers", body).seconds(60));
    };
    let mut body = json!({ "access": r.access });
    match r.target {
        Some(target) => body["target"] = json!(target),
        None => {
            body["endpoint"] = json!(trim(&r.address));
            body["name"] = json!(r.my_name);
        }
    }
    let route = format!("/api/peers/{}/link-back", segment(&source));
    Some(CallPlan::post(route, body).seconds(60))
}

#[uniffi::export]
pub fn link_not_connected() -> String {
    NOT_CONNECTED.into()
}

/// "Forget". A link of this machine is deleted; that of another one is taken off by it.
#[uniffi::export]
pub fn unlink_plan(my_id: String, from: String, to: String) -> CallPlan {
    if from == my_id {
        return CallPlan::new(
            crate::request::RequestMethod::Delete,
            format!("/api/peers/{}", segment(&to)),
        );
    }
    let route = format!("/api/peers/{}/unlink", segment(&from));
    CallPlan::post(route, json!({ "target": to })).seconds(60)
}

/// Why a link or an unlink did not work; none when it did.
#[uniffi::export]
pub fn map_link_failure(status: u16, body: String, this_machine: String) -> Option<String> {
    if is_ok(status) {
        return None;
    }
    if status == 0 {
        return Some("This app could not reach its environment.".into());
    }
    let v: Value = serde_json::from_str(&body).unwrap_or_default();
    let detail = v["detail"].as_str().filter(|d| !d.is_empty());
    Some(match v["error"].as_str() {
        Some("unreachable") => "The machine did not answer.".into(),
        Some("refused") => detail.unwrap_or("The machine refused the link.").into(),
        Some("not_linked") => format!("{this_machine} does not link to that machine."),
        _ => format!("HTTP {status}"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn peers_json(n: usize) -> String {
        let one = |i: usize| {
            json!({"environment_id": format!("e{i}"), "name": format!("M{i}"),
                "endpoint": format!("http://m{i}:7433"), "host_pubkey_b64": "k",
                "status": (["connected", "paired", "offline"][i % 3]), "linked_at_ms": 1})
        };
        json!((0..n).map(one).collect::<Vec<_>>()).to_string()
    }
    fn link(id: &str, access: Option<&str>) -> MapMachineLink {
        MapMachineLink {
            environment_id: id.into(),
            name: format!("N {id}"),
            endpoint: "http://x".into(),
            access: access.map(Into::into),
        }
    }
    fn map(n: usize, links: &[(&str, MachineLinks)], expanded: bool) -> LinkMap {
        link_map(LinkMapInput {
            my_id: "me".into(),
            my_name: "Desk".into(),
            this_machine: "This PC".into(),
            my_endpoint: "http://127.0.0.1:7433".into(),
            connected: true,
            peers_json: peers_json(n),
            names: HashMap::from([("e1".into(), "Studio".into())]),
            links: links
                .iter()
                .map(|(id, l)| (id.to_string(), l.clone()))
                .collect(),
            relay: Some("online".into()),
            expanded,
        })
    }
    fn holds(links: Vec<MapMachineLink>) -> MachineLinks {
        MachineLinks::Loaded { links }
    }

    #[test]
    fn the_map_holds_the_links_of_the_others() {
        let back = holds(vec![link("me", Some("auto")), link("far", None)]);
        let m = map(
            2,
            &[("e0", back), ("e1", MachineLinks::NotConnected)],
            false,
        );
        let subtitles: Vec<&str> = m.nodes.iter().map(|n| n.subtitle.as_str()).collect();
        assert_eq!(
            subtitles,
            [
                "This device · Relay online",
                "In use · 1 link in",
                "Not connected",
                "Known only through a link"
            ]
        );
        assert_eq!(m.nodes[2].name, "Studio");
        assert_eq!(m.summary, "4 machines, 4 links");
        assert!(m.edges[0].both_ways && !m.edges[1].both_ways);
        assert_eq!(m.edges[2].access_label, "Auto");
        assert_eq!(m.edges[3].access_label, "Full access");
        assert!(m.cluster.is_none() && !m.can_fold);
        assert_eq!(map(0, &[], false).summary, "1 machine, 0 links");
    }

    #[test]
    fn a_long_column_folds() {
        assert!(map(8, &[], false).cluster.is_none());
        let m = map(9, &[], false);
        assert_eq!(m.shown_peers.len(), 6);
        let c = m.cluster.unwrap();
        assert_eq!((c.label.as_str(), c.ids.len()), ("+3", 3));
        assert_eq!(c.spoken, "M6–M8, 3 machines linked from Desk. 1 in use.");
        let m = map(9, &[], true);
        assert!(m.cluster.is_none() && m.can_fold && m.shown_peers.len() == 9);
    }

    #[test]
    fn a_machine_tells_its_links() {
        let of = |m: &LinkMap, id: &str, l| link_node_details(m.clone(), id.into(), l).unwrap();
        let back = holds(vec![link("me", None), link("far", None)]);
        let m = map(2, &[("e0", back.clone())], false);
        let me = of(&m, "me", None);
        assert_eq!(me.outgoing_title.as_deref(), Some("Links to 2 machines"));
        assert_eq!(me.incoming_title, "Linked from 1 machine");
        let both = of(&m, "e0", Some(back));
        assert_eq!((both.links.len(), both.can_link_back), (2, false));
        assert!(both.links_note.is_some() && both.note.is_none());
        let far = of(&m, "far", None);
        assert_eq!((far.links.len(), far.outgoing_title), (1, None));
        let one = of(&m, "e1", Some(holds(vec![])));
        assert!(one.can_link_back);
        assert_eq!(one.outgoing_title.as_deref(), Some("Links to no one"));
        let away = of(&m, "e1", Some(MachineLinks::NotConnected));
        assert!(!away.can_link_back && away.outgoing_title.is_none());
        let why = MachineLinks::Failed { why: "no".into() };
        assert_eq!(
            of(&m, "e1", Some(why)).note.as_deref(),
            Some("Could not load the links Studio holds: no")
        );
        assert!(link_node_details(m, "none".into(), None).is_none());
    }

    fn sheet(m: &LinkMap, set: impl Fn(&mut MapLinkSheetInput)) -> MapLinkSheet {
        let mut i = MapLinkSheetInput {
            map: m.clone(),
            source: None,
            preset: vec![],
            selected: vec![],
            outcomes: HashMap::new(),
            linking: vec![],
            also_back: true,
            busy: false,
        };
        set(&mut i);
        map_link_sheet(i)
    }

    #[test]
    fn the_sheet_offers_what_can_be_linked() {
        let m = map(2, &[("e0", holds(vec![link("far", None)]))], false);
        let s = sheet(&m, |_| ());
        assert_eq!(s.title, "Link several machines from Desk");
        assert_eq!(s.rows.len(), 2);
        assert_eq!(s.rows[0].status, "Linked");
        assert_eq!(
            s.notes,
            ["1 machine needs a pairing code, so it is not listed."]
        );
        assert!(s.needs_address && s.offers_back && s.can_select);
        assert_eq!(s.button, "Link 0 machines");
        let s = sheet(&m, |i| {
            i.preset = vec!["e1".into()];
            i.selected = i.preset.clone();
        });
        assert_eq!((s.title.as_str(), s.button.as_str()), {
            ("Link Desk to Studio", "Link 1 machine")
        });
        assert!(s.all_selected && s.notes[0].starts_with("Already linked."));
        let s = sheet(&m, |i| {
            i.source = Some("e0".into());
            i.selected = vec!["e1".into()];
        });
        assert_eq!(s.rows[0].name, "Desk");
        assert!(s.rows[0].is_this && !s.needs_address);
        assert_eq!(
            s.notes[1],
            "Desk links to Studio at full access, so it gets the pairing code. No code to paste."
        );
        let none = sheet(&map(0, &[], false), |_| ());
        assert!(none.empty.unwrap().starts_with("This app knows no other"));
    }

    #[test]
    fn a_run_says_how_it_ended() {
        let m = map(3, &[], false);
        let ok = |back: Option<&str>| LinkOutcome::Linked {
            back_failure: back.map(Into::into),
        };
        let no = LinkOutcome::Failed { why: "no".into() };
        let s = sheet(&m, |i| {
            i.outcomes = HashMap::from([
                ("e0".into(), ok(None)),
                ("e1".into(), ok(Some("off"))),
                ("e2".into(), no.clone()),
            ]);
            i.selected = vec!["e2".into()];
        });
        let status: Vec<&str> = s.rows.iter().map(|r| r.status.as_str()).collect();
        assert_eq!(status, ["Linked both ways", "Linked one way", "Failed"]);
        assert_eq!(s.rows[1].error.as_deref(), Some("Could not link back: off"));
        assert_eq!(
            s.summary.as_deref(),
            Some(
                "Linked 2 of 3. The ones that failed stay selected, so you can try them again. 1 machine could not link back."
            )
        );
        assert!(s.shows_button);
        let s = sheet(&m, |i| {
            i.outcomes = HashMap::from([("e0".into(), ok(None))]);
            i.also_back = false;
        });
        assert_eq!(s.summary.as_deref(), Some("Linked 1 machine."));
        assert!(!s.shows_button && s.rows[0].done && s.rows[0].status == "Linked");
    }

    #[test]
    fn calls_and_refusals() {
        let plan = |source: Option<&str>, target: Option<&str>| {
            let r = LinkRequest {
                source: source.map(Into::into),
                target: target.map(Into::into),
                access: "auto".into(),
                address: " http://a ".into(),
                my_name: "Desk".into(),
            };
            map_link_plan(r, peers_json(1), 9)
        };
        let renew = plan(None, Some("e0")).unwrap();
        assert_eq!(renew.path, "/api/peers");
        assert!(renew.body.unwrap().contains(r#""linked_at_ms":9"#));
        assert!(plan(None, Some("e7")).is_none());
        let me = plan(Some("e0"), None).unwrap();
        assert_eq!(me.path, "/api/peers/e0/link-back");
        assert!(me.body.unwrap().contains(r#""endpoint":"http://a""#));
        assert!(
            plan(Some("e0"), Some("e1"))
                .unwrap()
                .body
                .unwrap()
                .contains(r#""target":"e1""#)
        );
        let off = |from: &str| unlink_plan("me".into(), from.into(), "e1".into());
        assert_eq!(off("me").path, "/api/peers/e1");
        assert_eq!(off("e0").path, "/api/peers/e0/unlink");
        let why = |s, b: &str| map_link_failure(s, b.into(), "This PC".into());
        assert_eq!(why(204, ""), None);
        for (s, b, t) in [
            (0, "", "This app could not reach its environment."),
            (
                502,
                r#"{"error":"unreachable"}"#,
                "The machine did not answer.",
            ),
            (403, r#"{"error":"refused","detail":"d"}"#, "d"),
            (
                403,
                r#"{"error":"refused"}"#,
                "The machine refused the link.",
            ),
            (
                404,
                r#"{"error":"not_linked"}"#,
                "This PC does not link to that machine.",
            ),
            (500, "x", "HTTP 500"),
        ] {
            assert_eq!(why(s, b).as_deref(), Some(t));
        }
        let read = |s, b: &str| machine_links(s, b.into());
        assert_eq!(read(502, ""), MachineLinks::NotConnected);
        assert_eq!(
            read(200, r#"{"links":[]}"#),
            MachineLinks::Loaded { links: vec![] }
        );
        assert!(matches!(read(500, "x"), MachineLinks::Failed { why } if why == "x"));
        let address = |ip: Option<&str>, host: &str, b| {
            my_link_address(ip.map(Into::into), host.into(), 7433, b)
        };
        assert_eq!(
            address(Some("100.1.1.1"), "d", true),
            "http://100.1.1.1:7433"
        );
        assert_eq!(address(None, "desk", true), "http://desk.local:7433");
        assert_eq!(address(None, "desk", false), "http://desk:7433");
        assert_eq!(map_access_levels().len(), 5);
    }
}
