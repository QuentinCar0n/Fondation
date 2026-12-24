//! Settings > MCP servers (`SettingsPageTools.swift`): the list, its editor, and the servers the
//! agents of this computer already have in their own files.

use std::collections::BTreeMap;

use serde_json::{Map, Value, json};

use super::{McpSignInState, mcp_sign_in_states};
use crate::logic::percent;
use crate::logic::plan::CallPlan;
use crate::request::RequestMethod;

const PATH: &str = "/api/mcp-servers";

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum McpServerTone {
    Off,
    Warning,
    Good,
}

/// Dot and word of a server, with the sentence of its tooltip.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpServerChip {
    pub label: String,
    pub detail: String,
    pub tone: McpServerTone,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum McpServerAction {
    SignIn,
    SignOut,
    CheckAgain,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpServerRow {
    pub name: String,
    /// Reached by URL; else a command of the machine.
    pub remote: bool,
    pub detail: String,
    pub enabled: bool,
    pub signed_in: bool,
    pub chip: Option<McpServerChip>,
    pub action: Option<McpServerAction>,
    /// Its settings as the machine gives them, for `mcp_server_draft` and `mcp_server_enabled_plan`.
    pub json: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpServerGroup {
    pub title: String,
    pub servers: Vec<McpServerRow>,
}

fn text<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or("")
}

fn words(v: &Value) -> Vec<String> {
    let list = v.as_array().map(Vec::as_slice).unwrap_or_default();
    let word = |a: &Value| a.as_str().map(Into::into);
    list.iter().filter_map(word).collect()
}

fn chip(remote: bool, enabled: bool, state: Option<&McpSignInState>) -> Option<McpServerChip> {
    use McpServerTone::*;
    let held = state.is_some_and(|s| s.sign_in == "signed-in");
    let of = |label: &str, detail: &str, tone| {
        Some(McpServerChip {
            label: label.into(),
            detail: detail.into(),
            tone,
        })
    };
    let pick = |yes, no| if held { yes } else { no };
    if !enabled {
        let detail = pick(
            "Turned off in settings. Fondation still holds its sign-in.",
            "Turned off in settings.",
        );
        return of("Turned off", detail, Off);
    }
    if !remote {
        let detail = pick(
            "Runs on this machine. Fondation still holds its sign-in.",
            "Runs on this machine; agents start it themselves.",
        );
        return of("Local", detail, Off);
    }
    let s = state?;
    match (s.unavailable.as_deref(), s.sign_in.as_str()) {
        (Some("insecure-address"), _) => {
            let detail = pick(
                "Plain HTTP to another machine; Fondation won't send it a sign-in. Fondation still holds its sign-in.",
                "Plain HTTP to another machine; Fondation won't send it a sign-in.",
            );
            of("Plain HTTP", detail, Warning)
        }
        (Some("uses-headers"), _) => {
            let detail = "Uses the headers set here. Every agent gets it.";
            of("Uses headers", detail, Good)
        }
        (_, "unreachable") => {
            let detail = "Couldn't reach it to check for a sign-in.";
            of("Unreachable", detail, Warning)
        }
        (_, "no-sign-in") => of("No sign-in", "Needs no sign-in. Every agent gets it.", Good),
        _ => None,
    }
}

/// The servers under "Signed in", "Needs sign-in" and "Other servers", without the empty groups.
/// `None`: not the answer of `McpCall::Servers`. `states`: that of `McpCall::States`.
#[uniffi::export]
pub fn mcp_server_groups(servers: String, states: Option<String>) -> Option<Vec<McpServerGroup>> {
    let list: Vec<Value> = serde_json::from_str(&servers).ok()?;
    let states = states.and_then(mcp_sign_in_states).unwrap_or_default();
    let mut groups: [(&str, Vec<McpServerRow>); 3] = [
        ("Signed in", vec![]),
        ("Needs sign-in", vec![]),
        ("Other servers", vec![]),
    ];
    for v in &list {
        let name = text(v, "name").to_owned();
        let remote = text(v, "transport") == "http";
        let enabled = v["enabled"].as_bool().unwrap_or(true);
        let state = states.iter().find(|s| s.name == name);
        let sign_in = state.map(|s| s.sign_in.as_str());
        let free = state.is_some_and(|s| s.unavailable.is_none());
        let group = match sign_in {
            Some("signed-in") if free => 0,
            Some("signed-out") => 1,
            _ => 2,
        };
        let address = text(v, "command_or_url").to_owned();
        let detail = if remote {
            address
        } else {
            let mut parts = vec![address];
            parts.extend(words(&v["args"]));
            parts.join(" ")
        };
        groups[group].1.push(McpServerRow {
            remote,
            detail,
            enabled,
            signed_in: sign_in == Some("signed-in"),
            chip: chip(remote, enabled, state),
            action: match sign_in {
                Some("signed-in") => Some(McpServerAction::SignOut),
                Some("signed-out") if free => Some(McpServerAction::SignIn),
                Some("unreachable") => Some(McpServerAction::CheckAgain),
                _ => None,
            },
            json: v.to_string(),
            name,
        });
    }
    let group = |(title, servers): (&str, Vec<McpServerRow>)| McpServerGroup {
        title: title.into(),
        servers,
    };
    let shown = groups.into_iter().filter(|(_, rows)| !rows.is_empty());
    Some(shown.map(group).collect())
}

/// The switch of a server. `None`: `json` is not the one of a row.
#[uniffi::export]
pub fn mcp_server_enabled_plan(json: String, on: bool) -> Option<CallPlan> {
    let mut v: Map<String, Value> = serde_json::from_str(&json).ok()?;
    v.insert("enabled".into(), json!(on));
    Some(CallPlan::post(PATH, Value::Object(v)))
}

#[uniffi::export]
pub fn mcp_server_delete_plan(name: String) -> CallPlan {
    let name = percent::encode(&name, "-._~");
    CallPlan::new(RequestMethod::Delete, format!("{PATH}/{name}"))
}

// ---- The editor ----

/// A header, or a variable of the environment.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpVariable {
    pub name: String,
    pub value: String,
    pub secret: bool,
    /// The name under which the machine holds this secret; an empty value keeps it.
    pub saved_as: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct McpServerDraft {
    /// The server that is edited; `None`: a new one.
    pub editing: Option<String>,
    pub enabled: bool,
    pub name: String,
    pub remote: bool,
    pub url: String,
    pub command: String,
    /// One on each line.
    pub args: String,
    pub variables: Vec<McpVariable>,
    /// "Client registration": Manual.
    pub manual_client: bool,
    pub client_id: String,
    pub client_secret: String,
    pub client_secret_saved: bool,
    pub issuer: String,
    pub token_endpoint: String,
}

/// The editor of a row of the list.
#[uniffi::export]
pub fn mcp_server_draft(json: String) -> Option<McpServerDraft> {
    let v: Value = serde_json::from_str(&json).ok()?;
    let name = v["name"].as_str()?.to_owned();
    let remote = text(&v, "transport") == "http";
    let address = text(&v, "command_or_url").to_owned();
    let secrets = words(&v["secret_keys"]);
    let kept = v[if remote { "headers" } else { "env" }].clone();
    let pairs: BTreeMap<String, String> = serde_json::from_value(kept).unwrap_or_default();
    let variable = |(name, value): (String, String)| {
        let secret = secrets.contains(&name);
        McpVariable {
            saved_as: secret.then(|| name.clone()),
            name,
            value,
            secret,
        }
    };
    let oauth = &v["oauth"];
    Some(McpServerDraft {
        editing: Some(name.clone()),
        enabled: v["enabled"].as_bool().unwrap_or(true),
        name,
        remote,
        args: words(&v["args"]).join("\n"),
        variables: pairs.into_iter().map(variable).collect(),
        url: if remote { address.clone() } else { "".into() },
        command: if remote { "".into() } else { address },
        manual_client: oauth.is_object(),
        client_id: text(oauth, "client_id").into(),
        client_secret: "".into(),
        client_secret_saved: oauth["client_secret_saved"].as_bool().unwrap_or(false),
        issuer: text(oauth, "issuer").into(),
        token_endpoint: text(oauth, "token_endpoint").into(),
    })
}

/// What is wrong in the editor, field by field.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct McpDraftProblems {
    /// Shown at once.
    pub name: Option<String>,
    pub url: Option<String>,
    /// The others are shown once a save was refused.
    pub command: Option<String>,
    pub client_id: Option<String>,
    /// One for each variable.
    pub variables: Vec<Option<String>>,
    /// The button is on: the name is right.
    pub can_try: bool,
    pub can_save: bool,
}

fn name_problem(d: &McpServerDraft, existing: &[String]) -> Option<&'static str> {
    let n = d.name.as_str();
    let fits = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit() || "_-".contains(c);
    let plain = n.starts_with(|c: char| c.is_ascii_lowercase()) && n.chars().all(fits);
    let taken = d.editing.as_deref() != Some(n) && existing.iter().any(|e| e == n);
    if n.is_empty() {
        None
    } else if n.contains(' ') {
        Some("Give it a name without spaces.")
    } else if !plain {
        Some("Use lowercase letters, digits, - and _, starting with a letter.")
    } else if taken {
        Some("Fondation already has a server with this name.")
    } else {
        None
    }
}

fn variable_problem(d: &McpServerDraft, v: &McpVariable) -> Option<String> {
    let n = v.name.trim();
    let kept = v.secret && v.saved_as.as_deref() == Some(&v.name);
    let same = d.variables.iter().filter(|o| o.name.trim() == n).count();
    if n.is_empty() || n.contains(' ') {
        Some("Give it a name without spaces.".into())
    } else if same > 1 {
        Some("This name is already used above.".into())
    } else if v.value.is_empty() && !kept {
        Some("Enter a value, or remove it.".into())
    } else {
        None
    }
}

/// `existing`: the names of the servers of the machine.
#[uniffi::export]
pub fn mcp_draft_problems(draft: McpServerDraft, existing: Vec<String>) -> McpDraftProblems {
    let d = &draft;
    let name = name_problem(d, &existing);
    let web = d.url.starts_with("http://") || d.url.starts_with("https://");
    let url = d.remote && !d.url.is_empty() && !web;
    let command = !d.remote && d.command.trim().is_empty();
    let client = d.remote && d.manual_client && d.client_id.trim().is_empty();
    let variables: Vec<_> = d.variables.iter().map(|v| variable_problem(d, v)).collect();
    let can_try = !d.name.is_empty() && name.is_none();
    let fields = !command && !client && (web || !d.remote);
    McpDraftProblems {
        name: name.map(Into::into),
        url: url.then(|| "Enter an http:// or https:// URL.".into()),
        command: command.then(|| "Enter the command that starts the server.".into()),
        client_id: client.then(|| "Enter the client ID you registered.".into()),
        can_try,
        can_save: can_try && fields && variables.iter().all(Option::is_none),
        variables,
    }
}

#[uniffi::export]
pub fn mcp_server_save_plan(draft: McpServerDraft) -> CallPlan {
    let d = draft;
    let name = |v: &McpVariable| v.name.trim().to_owned();
    let pairs = d.variables.iter().map(|v| (name(v), json!(v.value)));
    let pairs: Map<String, Value> = pairs.collect();
    let secrets = d.variables.iter().filter(|v| v.secret).map(name);
    let args = d.args.lines().map(str::trim).filter(|a| !a.is_empty());
    let args: Vec<_> = if d.remote { vec![] } else { args.collect() };
    let mut body = json!({
        "name": d.name,
        "transport": if d.remote { "http" } else { "stdio" },
        "command_or_url": if d.remote { d.url.as_str() } else { d.command.trim() },
        "args": args,
        "enabled": d.editing.is_none() || d.enabled,
        "env": {},
        "headers": {},
        "secret_keys": secrets.collect::<Vec<_>>(),
    });
    body[if d.remote { "headers" } else { "env" }] = Value::Object(pairs);
    if d.remote && d.manual_client {
        let mut oauth = json!({
            "client_id": d.client_id.trim(),
            "client_secret": d.client_secret,
            "client_secret_saved": d.client_secret.is_empty() && d.client_secret_saved,
        });
        for (key, value) in [("issuer", &d.issuer), ("token_endpoint", &d.token_endpoint)] {
            if !value.trim().is_empty() {
                oauth[key] = json!(value.trim());
            }
        }
        body["oauth"] = oauth;
    }
    CallPlan::post(PATH, body)
}

// ---- Found in your agents ----

/// A file where an agent names its servers.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AgentMcpFile {
    pub agent: String,
    /// From the home folder of the user, with `/`.
    pub path: String,
}

/// A server of the agents that Fondation can take.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AgentMcpServer {
    pub name: String,
    pub remote: bool,
    pub address: String,
    pub agents: Vec<String>,
    /// Settings of the agent that the copy does not keep.
    pub dropped: Vec<String>,
    pub draft: McpServerDraft,
}

const FILES: [(&str, &str); 4] = [
    ("Codex", ".codex/config.toml"),
    ("Claude", ".claude.json"),
    ("Kiro", ".kiro/settings/mcp.json"),
    ("Antigravity", ".gemini/antigravity/mcp_config.json"),
];

#[uniffi::export]
pub fn agent_mcp_files() -> Vec<AgentMcpFile> {
    let file = |(agent, path): &(&str, &str)| AgentMcpFile {
        agent: (*agent).into(),
        path: (*path).into(),
    };
    FILES.iter().map(file).collect()
}

/// One table of an agent, whatever the format of its file. `None`: neither a command nor a URL.
fn found(agent: &str, name: &str, table: &Map<String, Value>) -> Option<AgentMcpServer> {
    let field = |k: &str| table.get(k).and_then(Value::as_str);
    let url = field("url").or_else(|| field("serverUrl"));
    let command = field("command").unwrap_or_default();
    if url.is_none() && command.is_empty() {
        return None;
    }
    let args = words(table.get("args").unwrap_or(&Value::Null));
    let kept = ["command", "args", "url", "serverUrl", "type"];
    let dropped = table.keys().filter(|k| !kept.contains(&k.as_str()));
    let mut dropped: Vec<String> = dropped.cloned().collect();
    dropped.sort();
    let mut line = vec![command.to_owned()];
    line.extend(args.clone());
    Some(AgentMcpServer {
        name: name.into(),
        remote: url.is_some(),
        address: url.map_or_else(|| line.join(" "), Into::into),
        agents: vec![agent.into()],
        dropped,
        draft: McpServerDraft {
            enabled: true,
            name: name.into(),
            remote: url.is_some(),
            url: url.unwrap_or_default().into(),
            command: command.into(),
            args: args.join("\n"),
            ..Default::default()
        },
    })
}

/// The first text of TOML in `raw` and what follows it. `None`: none, or a comment is before it.
fn toml_text(raw: &str) -> Option<(String, &str)> {
    let at = raw.find(['"', '\'', '#'])?;
    let quote = raw[at..].chars().next().filter(|c| *c != '#')?;
    let body = &raw[at + 1..];
    let mut out = String::new();
    let mut chars = body.char_indices();
    while let Some((i, c)) = chars.next() {
        if c == quote {
            return Some((out, &body[i + 1..]));
        }
        if c != '\\' || quote == '\'' {
            out.push(c);
            continue;
        }
        match chars.next()?.1 {
            'n' => out.push('\n'),
            't' => out.push('\t'),
            c => out.push(c),
        }
    }
    None
}

/// A text or a list of texts. Anything else is `null`: its name is all that is told.
fn toml_value(raw: &str) -> Value {
    let raw = raw.trim();
    if !raw.starts_with('[') {
        return toml_text(raw)
            .filter(|_| raw.starts_with(['"', '\'']))
            .map_or(Value::Null, |(t, _)| json!(t));
    }
    let mut texts = vec![];
    let mut rest = raw;
    while let Some((t, next)) = toml_text(rest) {
        texts.push(t);
        rest = next;
    }
    json!(texts)
}

/// The tables `[mcp_servers.<name>]` of Codex; a list may go over several lines.
fn codex(toml: &str) -> Vec<(String, Map<String, Value>)> {
    let mut out: Vec<(String, Map<String, Value>)> = vec![];
    let mut open = false;
    let mut lines = toml.lines();
    while let Some(line) = lines.next() {
        let line = line.trim();
        if line.starts_with('[') {
            let inner = line.trim_start_matches('[');
            let inner = inner.split(']').next().unwrap_or("").trim();
            let name = inner.strip_prefix("mcp_servers.").unwrap_or("");
            let quoted = name.starts_with(['"', '\'']);
            let bare = name.trim_matches(['"', '\'']);
            open = !bare.is_empty() && (quoted || !bare.contains('.'));
            if open {
                out.push((bare.into(), Map::new()));
            } else if let Some((server, table)) = name.split_once('.') {
                // `[mcp_servers.github.env]`: a setting of the server above.
                if let Some((_, own)) = out.iter_mut().find(|(n, _)| n == server) {
                    own.insert(table.into(), Value::Null);
                }
            }
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if !open || line.starts_with('#') {
            continue;
        }
        let mut value = value.trim().to_owned();
        while value.starts_with('[') && !value.contains(']') {
            let Some(next) = lines.next() else { break };
            value.push(' ');
            value.push_str(next.trim());
        }
        if let Some((_, table)) = out.last_mut() {
            table.insert(key.trim().trim_matches('"').into(), toml_value(&value));
        }
    }
    out
}

/// The tables `mcpServers` of a JSON file.
fn json_tables(text: &str) -> Vec<(String, Map<String, Value>)> {
    let v: Value = serde_json::from_str(text).unwrap_or_default();
    let servers = v["mcpServers"].as_object().cloned().unwrap_or_default();
    let table = |(name, t): (String, Value)| Some((name, t.as_object()?.clone()));
    servers.into_iter().filter_map(table).collect()
}

/// The servers in the files that could be read. `texts`: one for each of `agent_mcp_files`.
#[uniffi::export]
pub fn agent_mcp_servers(texts: Vec<Option<String>>) -> Vec<AgentMcpServer> {
    let mut merged: Vec<AgentMcpServer> = vec![];
    for ((agent, path), text) in FILES.iter().zip(texts) {
        let Some(text) = text else { continue };
        let toml = path.ends_with(".toml");
        let tables = if toml {
            codex(&text)
        } else {
            json_tables(&text)
        };
        for (name, table) in tables {
            let Some(server) = found(agent, &name, &table) else {
                continue;
            };
            let same = merged
                .iter_mut()
                .find(|m| m.name == server.name && m.address == server.address);
            match same {
                Some(m) => m.agents.push((*agent).into()),
                None => merged.push(server),
            }
        }
    }
    merged.sort_by(|a, b| a.name.cmp(&b.name));
    merged
}

#[cfg(test)]
mod tests {
    use super::*;

    const SERVERS: &str = r#"[
        {"name":"files","transport":"stdio","command_or_url":"npx","args":["-y","files"],"enabled":true,"env":{"KEY":"","ROOT":"/x"},"secret_keys":["KEY"]},
        {"name":"linear","transport":"http","command_or_url":"https://mcp.linear.app/mcp","args":[],"enabled":true},
        {"name":"sentry","transport":"http","command_or_url":"https://s","args":[],"enabled":false}]"#;

    fn chip_of(sign_in: &str, unavailable: Option<&str>) -> Option<String> {
        let state = McpSignInState {
            name: "x".into(),
            sign_in: sign_in.into(),
            unavailable: unavailable.map(Into::into),
            signed_in_at_ms: None,
        };
        chip(true, true, Some(&state)).map(|c| c.label)
    }

    #[test]
    fn groups_and_chips() {
        let groups = mcp_server_groups(SERVERS.into(), None).unwrap();
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].title, "Other servers");
        let of = |i: usize| &groups[0].servers[i];
        assert_eq!(of(0).detail, "npx -y files");
        assert_eq!(of(0).chip.as_ref().unwrap().label, "Local");
        assert_eq!(of(1).chip, None);
        assert_eq!(of(2).chip.as_ref().unwrap().label, "Turned off");
        assert!(mcp_server_groups("no".into(), None).is_none());
        assert_eq!(chip_of("signed-in", None), None);
        let label = |s: &str, u| chip_of(s, u).unwrap();
        assert_eq!(label("signed-out", Some("insecure-address")), "Plain HTTP");
        assert_eq!(label("", Some("uses-headers")), "Uses headers");
        assert_eq!(label("unreachable", None), "Unreachable");
        assert_eq!(label("no-sign-in", None), "No sign-in");
    }

    #[test]
    fn a_draft_goes_round_and_keeps_its_secrets() {
        let rows = mcp_server_groups(SERVERS.into(), None).unwrap();
        let mut d = mcp_server_draft(rows[0].servers[0].json.clone()).unwrap();
        assert!(mcp_draft_problems(d.clone(), vec!["files".into()]).can_save);
        let body = mcp_server_save_plan(d.clone()).body.unwrap();
        let body: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(body["env"], json!({"KEY": "", "ROOT": "/x"}));
        assert_eq!(body["secret_keys"], json!(["KEY"]));
        // Another name: the machine has no value for it.
        d.variables[0].name = "TOKEN".into();
        let p = mcp_draft_problems(d.clone(), vec![]);
        let first = p.variables[0].as_deref();
        assert_eq!(first, Some("Enter a value, or remove it."));
        assert!(p.can_try && !p.can_save);
        d.variables[0].name = "ROOT".into();
        let p = mcp_draft_problems(d, vec![]);
        let second = p.variables[1].as_deref();
        assert_eq!(second, Some("This name is already used above."));
    }

    #[test]
    fn a_server_that_is_off_stays_off_when_it_is_edited() {
        let rows = mcp_server_groups(SERVERS.into(), None).unwrap();
        let d = mcp_server_draft(rows[0].servers[2].json.clone()).unwrap();
        let body = mcp_server_save_plan(d).body.unwrap();
        let body: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(body["enabled"], false);
        let plan = mcp_server_enabled_plan(rows[0].servers[2].json.clone(), true).unwrap();
        assert!(plan.body.unwrap().contains("\"enabled\":true"));
        assert_eq!(
            mcp_server_delete_plan("a b".into()).path,
            "/api/mcp-servers/a%20b"
        );
    }

    #[test]
    fn names_addresses_and_clients() {
        let of = |name: &str| {
            let d = McpServerDraft {
                name: name.into(),
                command: "x".into(),
                ..Default::default()
            };
            mcp_draft_problems(d, vec!["github".into()])
        };
        assert!(of("a-1").can_save);
        assert!(!of("").can_try && of("").name.is_none());
        for bad in ["a b", "Github", "1a", "github"] {
            assert!(of(bad).name.is_some(), "{bad}");
        }
        let mut d = McpServerDraft {
            name: "g".into(),
            remote: true,
            url: "httpx".into(),
            manual_client: true,
            ..Default::default()
        };
        let p = mcp_draft_problems(d.clone(), vec![]);
        assert!(p.url.is_some() && p.client_id.is_some() && !p.can_save);
        d.url = "https://x".into();
        d.client_id = " id ".into();
        d.issuer = " ".into();
        assert!(mcp_draft_problems(d.clone(), vec![]).can_save);
        let body = mcp_server_save_plan(d).body.unwrap();
        let body: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(body["oauth"]["client_id"], "id");
        assert_eq!(body["oauth"]["issuer"], Value::Null);
        assert_eq!(body["enabled"], true);
    }

    #[test]
    fn the_files_of_the_agents() {
        let toml = "model = \"x\"\n[mcp_servers.github]\ncommand = \"npx\" # run\nargs = [\n  \"-y\",\n  'gh, x',\n]\nstartup_timeout_sec = 9\n[mcp_servers.github.env]\nTOKEN = \"t\"\n[mcp_servers.\"docs.site\"]\nurl = \"https://d\"\n[other]\ncommand = \"no\"";
        let claude = r#"{"mcpServers":{"docs.site":{"type":"http","url":"https://d"},"empty":{},"a":{"command":"C:\\a.exe","env":{}}}}"#;
        let all = agent_mcp_servers(vec![Some(toml.into()), Some(claude.into()), None, None]);
        let names: Vec<_> = all.iter().map(|s| s.name.as_str()).collect();
        assert_eq!(names, ["a", "docs.site", "github"]);
        assert_eq!(all[0].dropped, ["env"]);
        assert_eq!(all[1].agents, ["Codex", "Claude"]);
        assert_eq!(all[2].address, "npx -y gh, x");
        assert_eq!(all[2].dropped, ["env", "startup_timeout_sec"]);
        assert_eq!(all[2].draft.args, "-y\ngh, x");
        assert_eq!(agent_mcp_files().len(), 4);
    }
}
