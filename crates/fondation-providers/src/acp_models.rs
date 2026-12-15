//! Model list an ACP agent publishes in its `session/new` reply, read the way T3's ACP registry
//! probe does (`normalizeAcpRegistryLiveConfiguration`): a `select` config option with id or
//! category `model` (OpenCode), else `models.availableModels` (ACP `unstable` models API). The
//! probe opens a session, reads the list, deletes the session and stops the agent: it never sends
//! `session/prompt`.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use fondation_protocol::ModelDescriptor;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;

/// One model the agent offers: its id (`azure/gpt-6-sol`) and display name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AcpModel {
    pub id: String,
    pub name: String,
}

/// How the agent switches model in a session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AcpModelControl {
    /// `session/set_config_option` with this config id (OpenCode: `model`).
    ConfigOption(String),
    /// `session/set_model` (ACP models API).
    SetModel,
}

/// Models and current model read from a `session/new` result (or a `config_option_update`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AcpModelCatalog {
    pub models: Vec<AcpModel>,
    pub current: Option<String>,
    pub control: AcpModelControl,
}

impl AcpModelCatalog {
    /// T3 `acpRegistryAdvertisesModelCatalog`: a real list has more than one entry.
    pub fn advertises(&self) -> bool {
        self.models.len() > 1
    }
}

fn model_config_option(config_options: &Value) -> Option<&Value> {
    config_options.as_array()?.iter().find(|c| {
        c.get("id").and_then(Value::as_str) == Some("model")
            || c.get("category").and_then(Value::as_str) == Some("model")
    })
}

/// T3 `flattenSelectChoices`: choices may be grouped (`{ name, options: [...] }`).
fn flatten_choices(options: &Value, out: &mut Vec<AcpModel>) {
    for o in options.as_array().into_iter().flatten() {
        if let Some(value) = o.get("value").and_then(Value::as_str) {
            let id = value.trim();
            if id.is_empty() || out.iter().any(|m| m.id == id) {
                continue;
            }
            let name = o
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|n| !n.is_empty());
            out.push(AcpModel {
                id: id.to_string(),
                name: name.unwrap_or(id).to_string(),
            });
        } else if let Some(group) = o.get("options") {
            flatten_choices(group, out);
        }
    }
}

/// Reads the model catalog from a `configOptions` array and an optional `models` object.
pub fn parse_catalog(
    config_options: Option<&Value>,
    models: Option<&Value>,
) -> Option<AcpModelCatalog> {
    if let Some(opt) = config_options.and_then(model_config_option) {
        if opt.get("type").and_then(Value::as_str) != Some("select") {
            return None;
        }
        let mut list = Vec::new();
        flatten_choices(opt.get("options").unwrap_or(&Value::Null), &mut list);
        return Some(AcpModelCatalog {
            models: list,
            current: opt
                .get("currentValue")
                .and_then(Value::as_str)
                .map(String::from),
            control: AcpModelControl::ConfigOption(
                opt.get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("model")
                    .to_string(),
            ),
        });
    }
    let m = models?;
    let mut list = Vec::new();
    for e in m
        .get("availableModels")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let Some(id) = e
            .get("modelId")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        if list.iter().any(|x: &AcpModel| x.id == id) {
            continue;
        }
        let name = e
            .get("name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|n| !n.is_empty());
        list.push(AcpModel {
            id: id.to_string(),
            name: name.unwrap_or(id).to_string(),
        });
    }
    Some(AcpModelCatalog {
        models: list,
        current: m
            .get("currentModelId")
            .and_then(Value::as_str)
            .map(String::from),
        control: AcpModelControl::SetModel,
    })
}

/// Catalog of a `session/new` JSON-RPC result object.
pub fn parse_session_result(result: &Value) -> Option<AcpModelCatalog> {
    parse_catalog(result.get("configOptions"), result.get("models"))
}

/// The request that selects `model` in `session_id`, or None when the agent has no catalog, the
/// model is the agent default (`acp-default`, `default`, `auto`), already current, or not offered
/// (T3 checks the session's choices before `setConfigOption` / `setSessionModel`).
pub fn set_model_request(
    catalog: Option<&AcpModelCatalog>,
    session_id: &str,
    model: &str,
    id: u64,
) -> Option<Value> {
    let catalog = catalog?;
    let model = model.trim();
    if model.is_empty() || matches!(model, "acp-default" | "default" | "Default" | "auto") {
        return None;
    }
    if catalog.current.as_deref() == Some(model) || !catalog.models.iter().any(|m| m.id == model) {
        return None;
    }
    Some(match &catalog.control {
        AcpModelControl::ConfigOption(config_id) => json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/set_config_option",
            "params": { "sessionId": session_id, "configId": config_id, "value": model }
        }),
        AcpModelControl::SetModel => json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/set_model",
            "params": { "sessionId": session_id, "modelId": model }
        }),
    })
}

/// Picker descriptors for a catalog: id and name, the agent's agents row kept on each.
pub fn descriptors(catalog: &AcpModelCatalog, agents: &[String]) -> Vec<ModelDescriptor> {
    catalog
        .models
        .iter()
        .map(|m| ModelDescriptor {
            id: m.id.clone(),
            label: m.name.clone(),
            context_window: 200_000,
            supports_reasoning: true,
            supports_fast_mode: false,
            agents: agents.to_vec(),
            ..Default::default()
        })
        .collect()
}

async fn send(stdin: &mut tokio::process::ChildStdin, v: &Value) -> std::io::Result<()> {
    stdin.write_all(format!("{v}\n").as_bytes()).await?;
    stdin.flush().await
}

/// Starts the agent, opens a session in `cwd` and returns the catalog it publishes, waiting up to
/// 5 s after `session/new` for a `config_option_update` (OpenCode sends the filtered list there,
/// as T3's probe reads it). The session is deleted when the agent supports it. No prompt is sent.
pub async fn probe(command: &str, args: &[String], cwd: &Path) -> Option<AcpModelCatalog> {
    let mut child = Command::new(command)
        .args(args)
        .current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .ok()?;
    let mut stdin = child.stdin.take()?;
    let mut lines = BufReader::new(child.stdout.take()?).lines();
    let out = tokio::time::timeout(Duration::from_secs(25), async {
        send(
            &mut stdin,
            &json!({
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": {
                    "protocolVersion": 1,
                    "clientCapabilities": {},
                    "clientInfo": { "name": "fondation-ultra", "version": "0.1.0" }
                }
            }),
        )
        .await
        .ok()?;
        let mut can_delete = false;
        let mut session: Option<(String, Option<AcpModelCatalog>)> = None;
        loop {
            let line = match &session {
                None => lines.next_line().await.ok()??,
                Some(_) => match tokio::time::timeout(Duration::from_secs(5), lines.next_line()).await {
                    Ok(Ok(Some(l))) => l,
                    _ => break,
                },
            };
            let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
            if v.get("id") == Some(&json!(1)) && v.get("method").is_none() {
                v.get("result")?;
                can_delete = v.pointer("/result/agentCapabilities/sessionCapabilities/delete").is_some();
                let cwd = cwd.display().to_string();
                send(
                    &mut stdin,
                    &json!({
                        "jsonrpc": "2.0", "id": 2, "method": "session/new",
                        "params": { "cwd": cwd, "mcpServers": [] }
                    }),
                )
                .await
                .ok()?;
            } else if v.get("id") == Some(&json!(2)) && v.get("method").is_none() {
                let result = v.get("result")?;
                let sid = result.get("sessionId").and_then(Value::as_str).unwrap_or_default().to_string();
                session = Some((sid, parse_session_result(result)));
            } else if v.pointer("/params/update/sessionUpdate").and_then(Value::as_str) == Some("config_option_update") {
                if let Some((_, cat)) = session.as_mut()
                    && let Some(update) = parse_catalog(v.pointer("/params/update/configOptions"), None) {
                        *cat = Some(update);
                        break;
                    }
            } else if let (Some(id), Some(_)) = (v.get("id").cloned(), v.get("method")) {
                // An agent request (permission, fs): refuse it, the probe does no work.
                let _ = send(
                    &mut stdin,
                    &json!({ "jsonrpc": "2.0", "id": id, "error": { "code": -32601, "message": "probe" } }),
                )
                .await;
            }
        }
        let (sid, catalog) = session?;
        if can_delete && !sid.is_empty() {
            let _ = send(
                &mut stdin,
                &json!({ "jsonrpc": "2.0", "id": 3, "method": "session/delete", "params": { "sessionId": sid } }),
            )
            .await;
            let _ = tokio::time::timeout(Duration::from_secs(3), async {
                while let Ok(Some(l)) = lines.next_line().await {
                    if serde_json::from_str::<Value>(&l).ok().and_then(|v| v.get("id").cloned()) == Some(json!(3)) {
                        break;
                    }
                }
            })
            .await;
        }
        catalog
    })
    .await
    .ok()
    .flatten();
    drop(stdin);
    let _ = child.kill().await;
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_grouped_select_and_models_api() {
        let opts = json!([
            { "id": "effort", "category": "thought_level", "type": "select", "options": [] },
            { "id": "model", "category": "model", "type": "select", "currentValue": "a/x",
              "options": [ { "value": "a/x", "name": "A / X" },
                           { "name": "B", "options": [ { "value": "b/y", "name": "B / Y" }, { "value": "a/x" } ] } ] }
        ]);
        let c = parse_catalog(Some(&opts), None).unwrap();
        assert_eq!(
            c.models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
            ["a/x", "b/y"]
        );
        assert_eq!(c.control, AcpModelControl::ConfigOption("model".into()));
        assert!(
            set_model_request(Some(&c), "s", "a/x", 5).is_none(),
            "already current"
        );
        assert!(
            set_model_request(Some(&c), "s", "zz", 5).is_none(),
            "not offered"
        );
        let r = set_model_request(Some(&c), "s", "b/y", 5).unwrap();
        assert_eq!(r["method"], "session/set_config_option");
        assert_eq!(r["params"]["value"], "b/y");

        let m = json!({ "currentModelId": "m1", "availableModels": [ { "modelId": "m1", "name": "One" }, { "modelId": "m2", "name": "Two" } ] });
        let c = parse_session_result(&json!({ "sessionId": "s", "models": m })).unwrap();
        assert!(c.advertises());
        let r = set_model_request(Some(&c), "s", "m2", 5).unwrap();
        assert_eq!(r["method"], "session/set_model");
        assert_eq!(r["params"]["modelId"], "m2");
        assert!(parse_session_result(&json!({ "sessionId": "s" })).is_none());
        assert!(set_model_request(Some(&c), "s", "acp-default", 5).is_none());
    }
}
