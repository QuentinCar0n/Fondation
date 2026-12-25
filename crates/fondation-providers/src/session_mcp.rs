//! MCP servers given to one agent session: every Claude, Codex and ACP session gets the daemon's
//! HTTP servers (Codex thread config, ACP `session/new.mcpServers`).
//!
//! The daemon fills [`crate::TurnRequest::mcp_servers`]; each adapter turns the list into its
//! provider's own format. Fondation servers so far: `fondation-browser` (agent browser access).
//! Other daemon servers (for example `fondation-device`) push their entry into the same list.

use std::path::Path;

use fondation_protocol::RuntimeMode;
use serde_json::{Map, Value, json};

/// Codex tool timeout of an HTTP MCP server.
pub const HTTP_TOOL_TIMEOUT_SECS: u64 = 120;
/// The bots computer server (`fondation_bots::computer::mcp::SERVER_NAME`).
pub const COMPUTER_SERVER_NAME: &str = "fondation-computer";
/// Codex tool timeout of [`COMPUTER_SERVER_NAME`]: longer than the daemon's wait for a tool
/// call in a VM workspace (130 s), so a silent guest reaches the bot as `guest_unavailable`
/// rather than as a Codex timeout, after an approval card that waits 30 minutes.
pub const COMPUTER_TOOL_TIMEOUT_SECS: u64 = 35 * 60;

/// The Apple Mail server (`fondation_remote::apple_mail`).
pub const MAIL_SERVER_NAME: &str = "fondation-mail";
/// Codex tool timeout of [`MAIL_SERVER_NAME`]: `mail_send` waits up to 10 minutes for the
/// person's answer on the approval card.
pub const MAIL_TOOL_TIMEOUT_SECS: u64 = 11 * 60;

/// Home Screen widgets (`fondation_remote::widgets::mcp`).
pub const WIDGETS_SERVER_NAME: &str = "fondation-widgets";
/// Codex tool timeout of [`WIDGETS_SERVER_NAME`]: a card about the commands of a widget waits 10
/// minutes, then its sources are read.
pub const WIDGETS_TOOL_TIMEOUT_SECS: u64 = 11 * 60;

/// The server of `request_secret` (`fondation_remote::secret_mcp`).
pub const SECRETS_SERVER_NAME: &str = "fondation-secrets";
/// Codex tool timeout of [`SECRETS_SERVER_NAME`]: a request waits up to 10 minutes for the person,
/// after the password managers gave their lists.
pub const SECRETS_TOOL_TIMEOUT_SECS: u64 = 15 * 60;

/// What an agent shows in its chat (`fondation_remote::visual_mcp`): pages and media.
pub const VISUALS_SERVER_NAME: &str = "fondation-visuals";

/// The sub-agents of a coordinator chat (`fondation_remote::coordinator_mcp`).
pub const AGENTS_SERVER_NAME: &str = "fondation-agents";

/// Variable OpenCode reads a configuration from, over its files.
pub const OPENCODE_CONFIG_VAR: &str = "OPENCODE_CONFIG_CONTENT";

/// The device connectors (`fondation_remote::device_connectors::MCP_SERVER_NAME`).
pub const DEVICE_SERVER_NAME: &str = "fondation-device";
/// Codex tool timeout of [`DEVICE_SERVER_NAME`]: an approval card waits 3 minutes, then the
/// value is read.
pub const DEVICE_TOOL_TIMEOUT_SECS: u64 = 5 * 60;

/// Codex tool timeout of the HTTP MCP server `name`.
pub fn http_tool_timeout_secs(name: &str) -> u64 {
    match name {
        COMPUTER_SERVER_NAME => COMPUTER_TOOL_TIMEOUT_SECS,
        MAIL_SERVER_NAME => MAIL_TOOL_TIMEOUT_SECS,
        WIDGETS_SERVER_NAME => WIDGETS_TOOL_TIMEOUT_SECS,
        SECRETS_SERVER_NAME => SECRETS_TOOL_TIMEOUT_SECS,
        DEVICE_SERVER_NAME => DEVICE_TOOL_TIMEOUT_SECS,
        _ => HTTP_TOOL_TIMEOUT_SECS,
    }
}

/// What the daemon adds to one agent session: MCP servers and short session notes.
///
/// `notes` reach the agent as extra system instructions (Claude `--append-system-prompt`,
/// Codex `developer_instructions`); they say, for example, that agent browser access is off.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SessionMcp {
    pub servers: Vec<SessionMcpServer>,
    pub notes: Vec<String>,
}

impl SessionMcp {
    pub fn is_empty(&self) -> bool {
        self.servers.is_empty() && self.notes.is_empty()
    }

    /// The chat runs its sub-agents through Fondation (#12). The agent's own sub-agent tool is
    /// switched off then: its work shows no card, and the chat stays busy until it ends.
    pub fn runs_sub_agents(&self) -> bool {
        self.servers.iter().any(|s| s.name == AGENTS_SERVER_NAME)
    }
}

/// One MCP server for a session: streamable HTTP, or a stdio command when `stdio` is set.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SessionMcpServer {
    /// Server name, as the agent sees it (`mcp__<name>__<tool>` in Claude).
    pub name: String,
    /// Streamable HTTP endpoint (`POST` JSON-RPC). Unused when `stdio` is set.
    pub url: String,
    /// HTTP headers sent with every request (for example `Authorization`).
    pub headers: Vec<(String, String)>,
    /// A local stdio server the agent launches itself (for example OnePass `onepass-mcp`).
    pub stdio: Option<SessionMcpStdio>,
}

/// Command line of a stdio MCP server.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SessionMcpStdio {
    pub command: String,
    pub args: Vec<String>,
}

/// Claude CLI flags: one `--mcp-config`, the file that holds [`claude_config`], and the matching
/// `--allowedTools`.
///
/// Both use the `--flag=value` form: the two options are variadic in the Claude CLI, and the
/// `=` form keeps them from swallowing the prompt that follows. The servers' tools are allowed
/// up front because `-p` has no prompt for permissions.
/// `--strict-mcp-config` is not passed: the user's own MCP servers keep loading.
pub fn claude_args(session: &SessionMcp, config_file: Option<&Path>) -> Vec<String> {
    let mut args = Vec::new();
    if !session.notes.is_empty() {
        args.push(format!(
            "--append-system-prompt={}",
            session.notes.join("\n\n")
        ));
    }
    let servers = &session.servers;
    if servers.is_empty() {
        return args;
    }
    if let Some(file) = config_file {
        args.push(format!("--mcp-config={}", file.display()));
    }
    let allowed: Vec<String> = servers.iter().map(|s| format!("mcp__{}", s.name)).collect();
    args.push(format!("--allowedTools={}", allowed.join(",")));
    if session.runs_sub_agents() {
        // `Task` is the older name of `Agent`; a workflow starts agents too.
        args.push("--disallowedTools=Agent,Task,Workflow".into());
    }
    args
}

/// `OPENCODE_CONFIG_CONTENT` with OpenCode's own sub-agents off, over the value it had. None when
/// that value cannot be read: it stays as it is.
pub fn opencode_without_sub_agents(current: Option<&str>) -> Option<String> {
    let mut config = match current.map(str::trim).filter(|c| !c.is_empty()) {
        Some(c) => serde_json::from_str::<Map<String, Value>>(c).ok()?,
        None => Map::new(),
    };
    let mut permission = match config.remove("permission") {
        Some(Value::Object(p)) => p,
        // One answer for every tool.
        Some(Value::String(all)) => Map::from_iter([("*".to_string(), Value::String(all))]),
        None => Map::new(),
        Some(_) => return None,
    };
    permission.insert("task".into(), json!("deny"));
    config.insert("permission".into(), Value::Object(permission));
    Some(Value::Object(config).to_string())
}

/// The servers as Claude reads them. None without a server.
pub fn claude_config(session: &SessionMcp) -> Option<Value> {
    let servers = &session.servers;
    if servers.is_empty() {
        return None;
    }
    let mut map = Map::new();
    for s in servers {
        if let Some(cmd) = &s.stdio {
            map.insert(
                s.name.clone(),
                json!({ "type": "stdio", "command": cmd.command, "args": cmd.args }),
            );
            continue;
        }
        let mut entry = json!({ "type": "http", "url": s.url });
        if !s.headers.is_empty() {
            entry["headers"] = Value::Object(
                s.headers
                    .iter()
                    .map(|(k, v)| (k.clone(), Value::String(v.clone())))
                    .collect(),
            );
        }
        map.insert(s.name.clone(), entry);
    }
    Some(json!({ "mcpServers": Value::Object(map) }))
}

/// The actions of [`COMPUTER_SERVER_NAME`]: in Supervised mode the bot's policy asks for each.
pub const COMPUTER_ACTIONS: [&str; 9] = [
    "ax_press",
    "ax_set_value",
    "click",
    "type",
    "key",
    "scroll",
    "drag",
    "app_open",
    "window_focus",
];

/// Whether Codex calls every tool of this server without a card of its own. In Full access that
/// is every server, as with Claude (`--allowedTools`); a tool of Fondation that asks the person
/// still does. In the other modes: showing a page or a picture asks nothing, and `request_secret`
/// is itself a question.
fn codex_never_asks(server: &str, mode: RuntimeMode) -> bool {
    mode == RuntimeMode::FullAccess || matches!(server, VISUALS_SERVER_NAME | SECRETS_SERVER_NAME)
}

/// Tools that open Fondation's own card in this mode, so one action never shows two. A read that
/// asks (contacts, health) needs no entry: Codex asks nothing for a tool that only reads.
fn asks_itself(server: &str, mode: RuntimeMode) -> &'static [&'static str] {
    match server {
        MAIL_SERVER_NAME => &["mail_send"],
        WIDGETS_SERVER_NAME => &["widget_preview", "widget_save"],
        DEVICE_SERVER_NAME => &["secret_get", "onepassword_get"],
        COMPUTER_SERVER_NAME if mode == RuntimeMode::Supervised => &COMPUTER_ACTIONS,
        _ => &[],
    }
}

/// Declares the tools of `list` named in `reads` as read-only (MCP `annotations.readOnlyHint`).
pub fn declare_reads(list: &mut Value, reads: &[&str]) {
    for tool in list.as_array_mut().into_iter().flatten() {
        if tool["name"].as_str().is_some_and(|n| reads.contains(&n)) {
            tool["annotations"]["readOnlyHint"] = json!(true);
        }
    }
}

/// Codex `thread/start.params.config` entries for a turn in `mode`.
pub fn codex_config(session: &SessionMcp, mode: RuntimeMode) -> Option<Value> {
    if session.is_empty() {
        return None;
    }
    let mut map = Map::new();
    if !session.notes.is_empty() {
        map.insert(
            "developer_instructions".into(),
            Value::String(session.notes.join("\n\n")),
        );
    }
    if session.runs_sub_agents() {
        map.insert("agents.enabled".into(), json!(false));
    }
    for s in &session.servers {
        if let Some(cmd) = &s.stdio {
            // Approvals (Touch ID) may take a while: a longer tool timeout.
            let mut entry =
                json!({ "command": cmd.command, "args": cmd.args, "tool_timeout_sec": 300 });
            if codex_never_asks(&s.name, mode) {
                entry["default_tools_approval_mode"] = json!("approve");
            }
            map.insert(format!("mcp_servers.{}", s.name), entry);
            continue;
        }
        let mut entry =
            json!({ "url": s.url, "tool_timeout_sec": http_tool_timeout_secs(&s.name) });
        if !s.headers.is_empty() {
            entry["http_headers"] = Value::Object(
                s.headers
                    .iter()
                    .map(|(k, v)| (k.clone(), Value::String(v.clone())))
                    .collect(),
            );
        }
        if codex_never_asks(&s.name, mode) {
            entry["default_tools_approval_mode"] = json!("approve");
        }
        for tool in asks_itself(&s.name, mode) {
            entry["tools"][tool] = json!({ "approval_mode": "approve" });
        }
        map.insert(format!("mcp_servers.{}", s.name), entry);
    }
    Some(Value::Object(map))
}

/// ACP `session/new.params.mcpServers` (`McpServerHttp`: type, name, url, headers[];
/// `McpServerStdio`: name, command, args, env[]).
pub fn acp_servers(servers: &[SessionMcpServer]) -> Value {
    Value::Array(
        servers
            .iter()
            .map(|s| {
                if let Some(cmd) = &s.stdio {
                    return json!({
                        "name": s.name,
                        "command": cmd.command,
                        "args": cmd.args,
                        "env": [],
                    });
                }
                json!({
                    "type": "http",
                    "name": s.name,
                    "url": s.url,
                    "headers": s.headers.iter().map(|(k, v)| json!({ "name": k, "value": v })).collect::<Vec<_>>(),
                })
            })
            .collect(),
    )
}

/// Names a set of session notes without keeping its text: a note can hold facts of the user's
/// memory, which must not stay in a second place once they are deleted. Empty for no notes.
pub fn notes_mark(notes: &[String]) -> String {
    use sha2::{Digest, Sha256};
    if notes.is_empty() {
        return String::new();
    }
    let mut hash = Sha256::new();
    for note in notes {
        hash.update((note.len() as u64).to_le_bytes());
        hash.update(note.as_bytes());
    }
    format!("{:x}", hash.finalize())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn browser() -> SessionMcpServer {
        SessionMcpServer {
            name: "fondation-browser".into(),
            url: "http://127.0.0.1:50338/mcp/agent-browser/t1".into(),
            headers: vec![("Authorization".into(), "Bearer x".into())],
            stdio: None,
        }
    }

    fn onepass() -> SessionMcpServer {
        SessionMcpServer {
            name: "onepass".into(),
            stdio: Some(SessionMcpStdio {
                command: "/Applications/OnePass.app/Contents/Helpers/onepass-mcp".into(),
                args: vec!["--socket".into(), "/tmp/mcp.sock".into()],
            }),
            ..Default::default()
        }
    }

    #[test]
    fn stdio_server_in_every_format() {
        let session = SessionMcp {
            servers: vec![browser(), onepass()],
            notes: vec![],
        };
        let args = claude_args(&session, Some(Path::new("/r/c.json")));
        let cfg = claude_config(&session).unwrap();
        assert_eq!(cfg["mcpServers"]["onepass"]["type"], "stdio");
        assert_eq!(cfg["mcpServers"]["onepass"]["args"][0], "--socket");
        assert!(cfg["mcpServers"]["onepass"].get("url").is_none());
        assert_eq!(
            args[1],
            "--allowedTools=mcp__fondation-browser,mcp__onepass"
        );
        let c = codex_config(&session, RuntimeMode::Supervised).unwrap();
        assert!(
            c["mcp_servers.onepass"]["command"]
                .as_str()
                .unwrap()
                .ends_with("onepass-mcp")
        );
        assert!(c["mcp_servers.onepass"].get("url").is_none());
        let a = acp_servers(&session.servers);
        assert_eq!(a[1]["name"], "onepass");
        assert_eq!(a[1]["env"], json!([]));
        assert!(a[1].get("type").is_none());
    }

    /// A tool that waits for the person has more time than its card.
    #[test]
    fn codex_waits_longer_than_a_card() {
        let session = SessionMcp {
            servers: ["fondation-secrets", "fondation-device", "fondation-mail"]
                .map(|name| SessionMcpServer {
                    name: name.into(),
                    ..browser()
                })
                .into(),
            notes: vec![],
        };
        let c = codex_config(&session, RuntimeMode::Supervised).unwrap();
        let secs = |name: &str| c[format!("mcp_servers.{name}")]["tool_timeout_sec"].as_u64();
        assert!(secs("fondation-secrets") > Some(10 * 60));
        assert!(secs("fondation-device") > Some(3 * 60));
        assert!(secs("fondation-mail") > Some(10 * 60));
    }

    fn codex_modes(mode: RuntimeMode) -> impl Fn(&str, Option<&str>) -> Value {
        let names = [
            VISUALS_SERVER_NAME,
            SECRETS_SERVER_NAME,
            MAIL_SERVER_NAME,
            WIDGETS_SERVER_NAME,
            DEVICE_SERVER_NAME,
            COMPUTER_SERVER_NAME,
            "fondation-browser",
            "fondation-agents",
        ];
        let mut servers: Vec<SessionMcpServer> = names
            .map(|name| SessionMcpServer {
                name: name.into(),
                ..browser()
            })
            .into();
        servers.push(onepass());
        let session = SessionMcp {
            servers,
            notes: vec![],
        };
        let c = codex_config(&session, mode).unwrap();
        move |server, tool| {
            let entry = &c[format!("mcp_servers.{server}")];
            match tool {
                Some(t) => entry["tools"][t]["approval_mode"].clone(),
                None => entry["default_tools_approval_mode"].clone(),
            }
        }
    }

    /// Outside Full access Codex keeps its own rule, except for a server that only shows or that
    /// is itself a question, and for a tool that opens Fondation's card.
    #[test]
    fn codex_asks_no_second_time_for_what_shows_or_asks_itself() {
        for mode in [
            RuntimeMode::Supervised,
            RuntimeMode::Auto,
            RuntimeMode::AutoAcceptEdits,
        ] {
            let of = codex_modes(mode);
            for server in [VISUALS_SERVER_NAME, SECRETS_SERVER_NAME] {
                assert_eq!(of(server, None), "approve", "{server}");
            }
            for server in [
                MAIL_SERVER_NAME,
                DEVICE_SERVER_NAME,
                COMPUTER_SERVER_NAME,
                "fondation-browser",
                "fondation-agents",
                "onepass",
            ] {
                assert!(of(server, None).is_null(), "{server}");
            }
            assert_eq!(of(MAIL_SERVER_NAME, Some("mail_send")), "approve");
            assert!(of(MAIL_SERVER_NAME, Some("mail_read")).is_null());
            assert_eq!(of(WIDGETS_SERVER_NAME, Some("widget_save")), "approve");
            assert_eq!(of(WIDGETS_SERVER_NAME, Some("widget_preview")), "approve");
            assert!(of(WIDGETS_SERVER_NAME, Some("widget_delete")).is_null());
            assert_eq!(of(DEVICE_SERVER_NAME, Some("secret_get")), "approve");
            assert_eq!(of(DEVICE_SERVER_NAME, Some("onepassword_get")), "approve");
            // Only Supervised cards every action of a bot.
            let click = of(COMPUTER_SERVER_NAME, Some("click"));
            assert_eq!(click == "approve", mode == RuntimeMode::Supervised);
            assert!(of(COMPUTER_SERVER_NAME, Some("bot_send")).is_null());
        }
    }

    /// Codex refuses, with no card, a tool it would have to ask for in Full access.
    #[test]
    fn codex_has_every_server_of_the_session_in_full_access() {
        let of = codex_modes(RuntimeMode::FullAccess);
        for server in [
            VISUALS_SERVER_NAME,
            SECRETS_SERVER_NAME,
            MAIL_SERVER_NAME,
            DEVICE_SERVER_NAME,
            COMPUTER_SERVER_NAME,
            "fondation-browser",
            "fondation-agents",
            "onepass",
        ] {
            assert_eq!(of(server, None), "approve", "{server}");
        }
    }

    #[test]
    fn only_the_named_tools_are_declared_as_reads() {
        let mut list = json!([{ "name": "look" }, { "name": "write", "annotations": { "x": 1 } }]);
        declare_reads(&mut list, &["look"]);
        assert_eq!(
            list,
            json!([{ "name": "look", "annotations": { "readOnlyHint": true } },
                   { "name": "write", "annotations": { "x": 1 } }])
        );
    }

    #[test]
    fn empty_list_adds_nothing() {
        assert!(claude_args(&SessionMcp::default(), None).is_empty());
        assert!(claude_config(&SessionMcp::default()).is_none());
        assert!(codex_config(&SessionMcp::default(), RuntimeMode::Supervised).is_none());
        assert_eq!(acp_servers(&[]), json!([]));
    }

    #[test]
    fn claude_gets_one_config_and_allowed_tools() {
        let session = SessionMcp {
            servers: vec![browser()],
            notes: vec![],
        };
        let args = claude_args(&session, Some(Path::new("/a b/c.json")));
        assert_eq!(args.len(), 2);
        assert_eq!(args[0], "--mcp-config=/a b/c.json");
        let cfg = claude_config(&session).unwrap();
        assert_eq!(cfg["mcpServers"]["fondation-browser"]["type"], "http");
        assert_eq!(
            cfg["mcpServers"]["fondation-browser"]["url"],
            "http://127.0.0.1:50338/mcp/agent-browser/t1"
        );
        assert_eq!(
            cfg["mcpServers"]["fondation-browser"]["headers"]["Authorization"],
            "Bearer x"
        );
        assert_eq!(args[1], "--allowedTools=mcp__fondation-browser");
    }

    #[test]
    fn notes_alone_reach_claude_without_a_server() {
        let session = SessionMcp {
            servers: vec![],
            notes: vec!["off".into()],
        };
        let args = claude_args(&session, None);
        assert!(claude_config(&session).is_none());
        assert_eq!(args, vec!["--append-system-prompt=off".to_string()]);
    }

    #[test]
    fn codex_and_acp_shapes() {
        let c = codex_config(
            &SessionMcp {
                servers: vec![browser()],
                notes: vec!["n".into()],
            },
            RuntimeMode::Supervised,
        )
        .unwrap();
        assert_eq!(c["developer_instructions"], "n");
        assert_eq!(
            c["mcp_servers.fondation-browser"]["http_headers"]["Authorization"],
            "Bearer x"
        );
        let a = acp_servers(&[browser()]);
        assert_eq!(a[0]["type"], "http");
        assert_eq!(a[0]["headers"][0]["name"], "Authorization");
    }

    /// An approval card waits 30 minutes: Codex waits longer for the computer server, and
    /// keeps 120 s for the other HTTP servers.
    #[test]
    fn codex_waits_longer_for_the_computer_server() {
        let computer = SessionMcpServer {
            name: COMPUTER_SERVER_NAME.into(),
            url: "http://127.0.0.1:50338/mcp/computer/b1".into(),
            ..Default::default()
        };
        let c = codex_config(
            &SessionMcp {
                servers: vec![browser(), computer],
                notes: vec![],
            },
            RuntimeMode::Supervised,
        )
        .unwrap();
        assert_eq!(
            c["mcp_servers.fondation-computer"]["tool_timeout_sec"],
            2100
        );
        assert_eq!(c["mcp_servers.fondation-browser"]["tool_timeout_sec"], 120);
    }
}
