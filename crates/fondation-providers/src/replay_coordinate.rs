//! Replay `/coordinate` (#12, coordinator chats): the scripted agent of a coordinator chat calls
//! `agent_start` on its session's `fondation-agents` MCP server once per line after the trigger,
//! as a real model would, then ends its turn. Each line is a sub-agent's task (`/question` in a
//! task makes that sub-agent ask the user). `/learn` (#15) calls `memory_remember` the same way,
//! once per line: what the person did not ask for waits for their review. For the E2E bench and
//! manual tests.

use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::session_mcp::SessionMcpServer;

/// The tasks: every non-empty line after the `/coordinate` line.
fn tasks(text: &str) -> Vec<String> {
    lines_after(text, "/coordinate")
}

/// Every non-empty line after the one that starts with `trigger`.
fn lines_after(text: &str, trigger: &str) -> Vec<String> {
    text.lines()
        .skip_while(|l| !l.trim().to_lowercase().starts_with(trigger))
        .skip(1)
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .map(String::from)
        .collect()
}

/// Runs `/coordinate` or `/learn` and says what was done, `None` for any other message.
pub(crate) async fn answer(servers: &[SessionMcpServer], text: &str) -> Option<String> {
    if text.to_lowercase().contains("/coordinate") {
        let tasks = tasks(text);
        return Some(match start_all(servers, &tasks).await {
            Ok(ids) => format!("Started {} sub-agents: {}.", ids.len(), tasks.join("; ")),
            Err(e) => format!("Could not start sub-agents: {e}"),
        });
    }
    if !(text.lines()).any(|l| l.trim().eq_ignore_ascii_case("/learn")) {
        return None;
    }
    let facts = lines_after(text, "/learn");
    Some(match propose_all(servers, &facts).await {
        Ok(()) => format!("Proposed {} memories.", facts.len()),
        Err(e) => format!("Could not propose memories: {e}"),
    })
}

/// Calls `agent_start` for each task; the sub-agents' ids, or why it could not.
async fn start_all(servers: &[SessionMcpServer], tasks: &[String]) -> Result<Vec<String>, String> {
    let mut ids = Vec::new();
    for (i, task) in tasks.iter().enumerate() {
        let title: String = task
            .split_whitespace()
            .filter(|w| !w.starts_with('/'))
            .take(5)
            .collect::<Vec<_>>()
            .join(" ");
        let arguments = json!({ "title": title, "task": task });
        let text = call(servers, "fondation-agents", i + 1, "agent_start", arguments).await?;
        ids.push(text);
    }
    Ok(ids)
}

/// Calls `memory_remember` for each fact (`subject: text`), as an agent that learned it by itself.
async fn propose_all(servers: &[SessionMcpServer], facts: &[String]) -> Result<(), String> {
    for (i, fact) in facts.iter().enumerate() {
        let (subject, text) = fact.split_once(": ").unwrap_or(("test note", fact));
        let arguments = json!({ "subject": subject, "text": text, "scope": "project" });
        call(
            servers,
            "fondation-memory",
            i + 1,
            "memory_remember",
            arguments,
        )
        .await?;
    }
    Ok(())
}

/// The text a tool of one of the session's servers answers.
async fn call(
    servers: &[SessionMcpServer],
    server: &str,
    id: usize,
    tool: &str,
    arguments: Value,
) -> Result<String, String> {
    let server = (servers.iter().find(|s| s.name == server))
        .ok_or_else(|| format!("This chat has no {server} server."))?;
    let body = json!({
        "jsonrpc": "2.0", "id": id, "method": "tools/call",
        "params": { "name": tool, "arguments": arguments }
    });
    let answer = post(server, &body).await?;
    let text = answer
        .pointer("/result/content/0/text")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    if answer.pointer("/result/isError") == Some(&json!(true)) || answer.get("error").is_some() {
        return Err(format!("{tool} refused: {text}{}", answer["error"]));
    }
    Ok(text)
}

/// One JSON-RPC POST over plain HTTP/1.1 to the daemon's own loopback endpoint.
async fn post(server: &SessionMcpServer, body: &Value) -> Result<Value, String> {
    let rest = server
        .url
        .strip_prefix("http://")
        .ok_or("The server is not a local http URL.")?;
    let (host, path) = rest.split_once('/').unwrap_or((rest, ""));
    let payload = body.to_string();
    let mut req = format!(
        "POST /{path} HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n",
        payload.len()
    );
    for (k, v) in &server.headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    req.push_str("\r\n");
    req.push_str(&payload);
    let io = async {
        let mut stream = tokio::net::TcpStream::connect(host).await?;
        stream.write_all(req.as_bytes()).await?;
        let mut out = Vec::new();
        stream.read_to_end(&mut out).await?;
        Ok::<_, std::io::Error>(out)
    };
    let raw = tokio::time::timeout(Duration::from_secs(20), io)
        .await
        .map_err(|_| "The server did not answer.".to_string())?
        .map_err(|e| e.to_string())?;
    let raw = String::from_utf8_lossy(&raw);
    let (head, body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
    if !head.starts_with("HTTP/1.1 200") {
        return Err(head.lines().next().unwrap_or_default().to_string());
    }
    // A chunked body: the JSON sits between the chunk sizes.
    let json_text = match (body.find('{'), body.rfind('}')) {
        (Some(a), Some(b)) if b >= a => &body[a..=b],
        _ => body,
    };
    serde_json::from_str(json_text).map_err(|e| format!("Bad answer from the server: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_line_after_the_trigger_is_a_task() {
        let t = tasks(
            "Split this up\n/coordinate\nFix the login tests\n\nCheck the transport /question\n",
        );
        assert_eq!(
            t,
            vec!["Fix the login tests", "Check the transport /question"]
        );
        assert!(tasks("no trigger").is_empty());
        assert_eq!(
            lines_after("From the team\n/learn\nStaging runs at night.", "/learn"),
            vec!["Staging runs at night."]
        );
    }
}
