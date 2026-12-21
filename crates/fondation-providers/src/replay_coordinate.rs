//! Replay `/coordinate` (#12, coordinator chats): the scripted agent of a coordinator chat calls
//! `agent_start` on its session's `fondation-agents` MCP server once per line after the trigger,
//! as a real model would, then ends its turn. Each line is a sub-agent's task (`/question` in a
//! task makes that sub-agent ask the user). For the E2E bench and manual tests.

use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::session_mcp::SessionMcpServer;

/// The tasks: every non-empty line after the `/coordinate` line.
pub(crate) fn tasks(text: &str) -> Vec<String> {
    text.lines()
        .skip_while(|l| !l.trim().to_lowercase().starts_with("/coordinate"))
        .skip(1)
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .map(String::from)
        .collect()
}

/// Calls `agent_start` for each task; the sub-agents' ids, or why it could not.
pub(crate) async fn start_all(
    servers: &[SessionMcpServer],
    tasks: &[String],
) -> Result<Vec<String>, String> {
    let server = servers
        .iter()
        .find(|s| s.name == "fondation-agents")
        .ok_or("This chat is not in coordinator mode: it has no fondation-agents server.")?;
    let mut ids = Vec::new();
    for (i, task) in tasks.iter().enumerate() {
        let title: String = task
            .split_whitespace()
            .filter(|w| !w.starts_with('/'))
            .take(5)
            .collect::<Vec<_>>()
            .join(" ");
        let body = json!({
            "jsonrpc": "2.0", "id": i + 1, "method": "tools/call",
            "params": { "name": "agent_start", "arguments": { "title": title, "task": task } }
        });
        let answer = post(server, &body).await?;
        let text = answer
            .pointer("/result/content/0/text")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        if answer.pointer("/result/isError") == Some(&json!(true)) || answer.get("error").is_some()
        {
            return Err(format!("agent_start refused: {text}{}", answer["error"]));
        }
        ids.push(text);
    }
    Ok(ids)
}

/// One JSON-RPC POST over plain HTTP/1.1 to the daemon's own loopback endpoint.
async fn post(server: &SessionMcpServer, body: &Value) -> Result<Value, String> {
    let rest = server
        .url
        .strip_prefix("http://")
        .ok_or("The fondation-agents server is not a local http URL.")?;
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
        .map_err(|_| "The fondation-agents server did not answer.".to_string())?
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
    serde_json::from_str(json_text).map_err(|e| format!("Bad answer from fondation-agents: {e}"))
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
    }
}
