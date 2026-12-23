//! Model list an ACP agent publishes in its `session/new` reply, read the way an ACP registry
//! probe does (`normalizeAcpRegistryLiveConfiguration`): a `select` config option with id or
//! category `model` (OpenCode), else `models.availableModels` (ACP `unstable` models API). The
//! probe opens a session, reads the list, deletes the session and stops the agent: it never sends
//! `session/prompt`.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use fondation_protocol::ModelDescriptor;
use serde_json::{Value, json};
use tokio::io::{AsyncWriteExt, BufReader};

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
    /// `acpRegistryAdvertisesModelCatalog`: a real list has more than one entry.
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

/// `flattenSelectChoices`: choices may be grouped (`{ name, options: [...] }`).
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
/// .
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

/// Picker descriptors for a catalog: short display name and upstream provider (see
/// [`display_name`]), the full id kept for selection, the agent's agents row kept on each.
pub fn descriptors(catalog: &AcpModelCatalog, agents: &[String]) -> Vec<ModelDescriptor> {
    let mut out: Vec<ModelDescriptor> = catalog
        .models
        .iter()
        .map(|m| {
            let (label, upstream) = display_name(&m.id, &m.name);
            ModelDescriptor {
                id: m.id.clone(),
                label,
                upstream,
                context_window: 200_000,
                supports_reasoning: true,
                supports_fast_mode: false,
                agents: agents.to_vec(),
                ..Default::default()
            }
        })
        .collect();
    disambiguate(&mut out);
    out
}

/// Two ids can shorten to the same name (`deepseek-v4.1-flash` and its dated
/// `-1017` build, or two deployments that differ only by case). The first keeps
/// the short name; each later one gets back the tag that was dropped, or its id.
fn disambiguate(models: &mut [ModelDescriptor]) {
    let mut seen = std::collections::HashSet::new();
    for model in models.iter_mut() {
        let key = (model.upstream.clone(), model.label.clone());
        if seen.insert(key) {
            continue;
        }
        let seg = model.id.rsplit('/').next().unwrap_or(&model.id).to_string();
        let tail = seg.rsplit(['-', '_']).next().unwrap_or("").to_string();
        let label = model.label.clone();
        let mut options = Vec::new();
        if !tail.is_empty() && tail != seg && !label.to_lowercase().contains(&tail.to_lowercase()) {
            options.push(format!("{label} {tail}"));
        }
        options.push(format!("{label} ({seg})"));
        options.push(format!("{label} ({})", model.id));
        let upstream = model.upstream.clone();
        let candidate = options
            .iter()
            .find(|c| !seen.contains(&(upstream.clone(), (*c).clone())))
            .unwrap_or(&options[options.len() - 1])
            .clone();
        seen.insert((upstream, candidate.clone()));
        model.label = candidate;
    }
}

/// Display casing of an upstream provider segment (`openrouter` gives "OpenRouter").
fn pretty_upstream(seg: &str) -> String {
    let known = [
        ("openrouter", "OpenRouter"),
        ("openai", "OpenAI"),
        ("anthropic", "Anthropic"),
        ("azure", "Azure"),
        ("google", "Google"),
        ("google-vertex", "Vertex AI"),
        ("vertex", "Vertex AI"),
        ("amazon-bedrock", "Amazon Bedrock"),
        ("bedrock", "Amazon Bedrock"),
        ("github-copilot", "GitHub Copilot"),
        ("opencode", "OpenCode Zen"),
        ("xai", "xAI"),
        ("x-ai", "xAI"),
        ("z-ai", "Z.ai"),
        ("zai", "Z.ai"),
        ("deepseek", "DeepSeek"),
        ("mistral", "Mistral"),
        ("groq", "Groq"),
        ("ollama", "Ollama"),
        ("lmstudio", "LM Studio"),
        ("moonshotai", "Moonshot AI"),
        ("qwen", "Qwen"),
        ("meta", "Meta"),
        ("nvidia", "NVIDIA"),
        ("fireworks", "Fireworks"),
        ("together", "Together"),
    ];
    let l = seg.to_lowercase();
    known
        .iter()
        .find(|(k, _)| *k == l)
        .map(|(_, v)| v.to_string())
        .unwrap_or_else(|| pretty_word(seg))
}

/// One word of a model slug with its usual casing: `gpt` gives "GPT", `deepseek` "DeepSeek",
/// `30b` "30B", `v4` "V4", anything else is capitalized.
fn pretty_word(w: &str) -> String {
    let l = w.to_lowercase();
    let known = [
        ("gpt", "GPT"),
        ("glm", "GLM"),
        ("mai", "MAI"),
        ("deepseek", "DeepSeek"),
        ("openai", "OpenAI"),
        ("xai", "xAI"),
        ("vl", "VL"),
        ("nvfp4", "NVFP4"),
        ("fp8", "FP8"),
        ("ai", "AI"),
        ("oss", "OSS"),
        ("llama", "Llama"),
        ("qwq", "QwQ"),
        ("minimax", "MiniMax"),
    ];
    if let Some((_, v)) = known.iter().find(|(k, _)| *k == l) {
        return v.to_string();
    }
    // o-series (`o3`, `o4`) stays lower case, as OpenAI writes it.
    if l.len() >= 2 && l.starts_with('o') && l[1..].chars().all(|c| c.is_ascii_digit()) {
        return l;
    }
    // Sizes and versions: `30b`, `a3b`, `v4`, `k2.7`.
    if l.chars().any(|c| c.is_ascii_digit())
        && l.chars().all(|c| c.is_ascii_alphanumeric() || c == '.')
    {
        return l.to_uppercase();
    }
    let mut c = w.chars();
    match c.next() {
        Some(f) => f.to_uppercase().chain(c).collect(),
        None => String::new(),
    }
}

fn is_digits(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| c.is_ascii_digit())
}

/// `true` for a release date tag: `20250929`, or `0731` / `1017` read as month and day.
fn is_date_tag(s: &str) -> bool {
    if s.len() == 8 && is_digits(s) {
        return s.starts_with("20");
    }
    if s.len() == 4 && is_digits(s) {
        let (m, d) = (
            s[..2].parse::<u32>().unwrap_or(0),
            s[2..].parse::<u32>().unwrap_or(0),
        );
        return (1..=12).contains(&m) && (1..=31).contains(&d);
    }
    false
}

/// Human name of a model slug (`claude-sonnet-4-5-20250929` gives "Claude Sonnet 4.5",
/// `gpt-5.1-fast` "GPT-5.1 Fast", `glm-5.3:free` "GLM 5.3 (free)"): path prefix and date tags
/// dropped, number runs joined into versions, words cased.
pub fn pretty_slug(slug: &str) -> String {
    let last = slug.rsplit('/').next().unwrap_or(slug);
    let (base, free) = match last.split_once(':') {
        Some((b, tag)) => (b, Some(tag)),
        None => (last, None),
    };
    // ISO dates (`-2025-09-29`) first, then one-token date tags.
    let mut toks: Vec<&str> = base
        .split(['-', '_', ' '])
        .filter(|t| !t.is_empty())
        .collect();
    if toks.len() > 3 {
        let n = toks.len();
        if toks[n - 3].len() == 4
            && is_digits(toks[n - 3])
            && toks[n - 3].starts_with("20")
            && toks[n - 2].len() == 2
            && is_digits(toks[n - 2])
            && toks[n - 1].len() == 2
            && is_digits(toks[n - 1])
        {
            toks.truncate(n - 3);
        }
    }
    while toks.len() > 1 && toks.last().is_some_and(|t| is_date_tag(t)) {
        toks.pop();
    }
    let mut words: Vec<String> = Vec::new();
    let mut i = 0;
    while i < toks.len() {
        let t = toks[i];
        // `4` `5` gives `4.5` (Claude style versions), a lone digit run stays.
        if is_digits(t) && t.len() <= 2 {
            let mut v = t.to_string();
            while i + 1 < toks.len() && is_digits(toks[i + 1]) && toks[i + 1].len() <= 2 {
                i += 1;
                v.push('.');
                v.push_str(toks[i]);
            }
            // `gpt` `5` gives `GPT-5`, as OpenAI writes it.
            if words.last().is_some_and(|w| w == "GPT") {
                let w = words.pop().unwrap_or_default();
                words.push(format!("{w}-{v}"));
            } else {
                words.push(v);
            }
        } else if words.last().is_some_and(|w| w == "GPT")
            && t.chars().next().is_some_and(|c| c.is_ascii_digit())
        {
            let w = words.pop().unwrap_or_default();
            words.push(format!("{w}-{t}"));
        } else {
            words.push(pretty_word(t));
        }
        i += 1;
    }
    let mut out = words.join(" ");
    if let Some(tag) = free.map(str::trim).filter(|t| !t.is_empty()) {
        out.push_str(&format!(" ({tag})"));
    }
    if out.is_empty() {
        slug.to_string()
    } else {
        out
    }
}

/// Short name and upstream provider of an agent model. The agent's own name wins when it is a real
/// display name (OpenCode: "Azure / Claude Fable 5.2" gives "Claude Fable 5.2" from "Azure"); a
/// name that is only the id or a slug (Gemini CLI: `gemini-2.5-pro`) is prettified. A trailing
/// "(Azure)" that repeats the upstream is dropped.
pub fn display_name(id: &str, name: &str) -> (String, Option<String>) {
    let name = name.trim();
    let (upstream, rest) = match name.split_once(" / ") {
        Some((u, r)) if !u.trim().is_empty() && !r.trim().is_empty() => {
            (Some(u.trim().to_string()), r.trim())
        }
        _ => (
            id.split_once('/')
                .map(|(u, _)| u)
                .filter(|u| !u.is_empty())
                .map(pretty_upstream),
            name,
        ),
    };
    let slug_like = rest.is_empty()
        || rest == id
        || (!rest.contains(' ')
            && (rest.contains('-') || rest.contains('/') || rest.contains('_')));
    let mut label = if slug_like {
        pretty_slug(if rest.is_empty() { id } else { rest })
    } else {
        rest.to_string()
    };
    if let Some(u) = &upstream {
        let tail = format!(" ({u})");
        if label.len() > tail.len() && label.to_lowercase().ends_with(&tail.to_lowercase()) {
            label.truncate(label.len() - tail.len());
        }
    }
    (label, upstream)
}

/// Extension status key of the retry notice an ACP agent sends while it retries its model.
pub const RETRY_STATUS_KEY: &str = "acp-retry";

/// Status line of an OpenCode retry notice: `_meta["opencode/retry"] = { attempt, nextRetryAt,
/// error }` on a `session/update` (on the update or on its params). "OpenCode (ACP) is retrying:
/// Request timed out, attempt 2". None when the update carries no retry notice.
pub fn retry_status(msg: &Value, label: &str) -> Option<String> {
    let meta = [
        "/params/update/_meta/opencode~1retry",
        "/params/_meta/opencode~1retry",
    ]
    .iter()
    .find_map(|p| msg.pointer(p))
    .filter(|m| m.is_object())?;
    let error = meta
        .get("error")
        .and_then(|e| {
            e.as_str()
                .map(str::to_string)
                .or_else(|| e.get("message").and_then(Value::as_str).map(str::to_string))
        })
        .map(|e| e.trim().to_string())
        .filter(|e| !e.is_empty());
    let attempt = meta.get("attempt").and_then(Value::as_u64);
    let mut text = format!("{label} is retrying");
    if let Some(e) = error {
        text.push_str(&format!(": {e}"));
    }
    if let Some(a) = attempt {
        text.push_str(&format!(", attempt {a}"));
    }
    Some(text)
}

/// Whether a non-text `session/update` ends the answer text written so far: a tool call (or its
/// update) or a plan. The text the agent writes after it is a new paragraph, not glued to the
/// previous sentence ("la compilation.La fiche", iPhone 2026-12-17).
pub fn ends_text_segment(msg: &Value) -> bool {
    msg.pointer("/params/update/sessionUpdate")
        .and_then(Value::as_str)
        .is_some_and(|k| k.starts_with("tool_call") || k == "plan")
}

/// Appends a message chunk to the answer text. `new_segment`: a tool call or plan came between the
/// previous chunk and this one, so the chunk starts a paragraph. Streaming chunks of one segment
/// are appended as they are.
pub fn append_answer_chunk(acc: &mut String, chunk: &str, new_segment: bool) {
    if new_segment && !chunk.trim().is_empty() && !acc.trim().is_empty() {
        let kept = acc.trim_end_matches([' ', '\t']).len();
        acc.truncate(kept);
        if !acc.ends_with("\n\n") {
            acc.push_str(if acc.ends_with('\n') { "\n" } else { "\n\n" });
        }
        acc.push_str(chunk.trim_start_matches([' ', '\t', '\n']));
        return;
    }
    acc.push_str(chunk);
}

async fn send(stdin: &mut tokio::process::ChildStdin, v: &Value) -> std::io::Result<()> {
    stdin.write_all(format!("{v}\n").as_bytes()).await?;
    stdin.flush().await
}

/// What a model probe found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbeOutcome {
    /// The agent opened a session; its catalog, None when it publishes no model list.
    Session(Option<AcpModelCatalog>),
    /// `session/new` failed with ACP `auth_required` (-32000): the agent needs a sign-in (Gemini
    /// CLI without a Google login or key).
    SignIn,
    /// The agent did not answer `initialize` or `session/new` in time, or could not start.
    NoReply,
}

/// `true` for the ACP `auth_required` error (code -32000, or a message about authentication).
fn is_auth_error(err: &Value) -> bool {
    err.get("code").and_then(Value::as_i64) == Some(-32000)
        || err
            .get("message")
            .and_then(Value::as_str)
            .is_some_and(|m| m.to_lowercase().contains("auth"))
}

/// Starts the agent, opens a session in `cwd` and returns the catalog it publishes, waiting up to
/// 5 s after `session/new` for a `config_option_update` (OpenCode sends the filtered list there,
/// where the probe reads it). The session is deleted when the agent supports it. No prompt is sent.
pub async fn probe(command: &str, args: &[String], cwd: &Path) -> Option<AcpModelCatalog> {
    match probe_outcome(command, args, cwd).await {
        ProbeOutcome::Session(c) => c,
        _ => None,
    }
}

/// [`probe`] that also tells a sign-in request and a silent agent apart.
pub async fn probe_outcome(command: &str, args: &[String], cwd: &Path) -> ProbeOutcome {
    probe_with_mcp(command, args, cwd).await.0
}

/// [`probe_outcome`], with whether the agent takes HTTP MCP servers
/// (`agentCapabilities.mcpCapabilities.http`); `None` when it did not answer `initialize`.
pub async fn probe_with_mcp(
    command: &str,
    args: &[String],
    cwd: &Path,
) -> (ProbeOutcome, Option<bool>) {
    let mut mcp_http = None;
    let outcome = probe_inner(command, args, cwd, &mut mcp_http).await;
    (outcome, mcp_http)
}

async fn probe_inner(
    command: &str,
    args: &[String],
    cwd: &Path,
    mcp_http: &mut Option<bool>,
) -> ProbeOutcome {
    // Windows: in a process tree, killed whole when the probe returns or times out.
    let Ok((mut child, _tree)) = crate::agent_process::spawn_agent(
        crate::agent_process::agent_command(Path::new(command))
            .args(args)
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true),
    ) else {
        return ProbeOutcome::NoReply;
    };
    let (Some(mut stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        return ProbeOutcome::NoReply;
    };
    let mut lines = fondation_platform::lines::LossyLines::new(BufReader::new(stdout));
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
                *mcp_http = Some(
                    v.pointer("/result/agentCapabilities/mcpCapabilities/http") == Some(&json!(true)),
                );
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
                if let Some(err) = v.get("error") {
                    return Some(if is_auth_error(err) { ProbeOutcome::SignIn } else { ProbeOutcome::Session(None) });
                }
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
        Some(ProbeOutcome::Session(catalog))
    })
    .await
    .ok()
    .flatten()
    .unwrap_or(ProbeOutcome::NoReply);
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

    #[test]
    fn short_names_drop_provider_prefix_and_dates() {
        let cases = [
            (
                "anthropic/claude-sonnet-4-5-20250929",
                "anthropic/claude-sonnet-4-5-20250929",
                "Claude Sonnet 4.5",
                Some("Anthropic"),
            ),
            ("openai/gpt-5", "gpt-5", "GPT-5", Some("OpenAI")),
            (
                "azure/gpt-5.1-fast",
                "Azure / GPT-5.1 Fast",
                "GPT-5.1 Fast",
                Some("Azure"),
            ),
            (
                "azure/gpt-6.3-astra",
                "Azure / GPT-6.3 Astra (Azure)",
                "GPT-6.3 Astra",
                Some("Azure"),
            ),
            (
                "openrouter/z-ai/glm-5.3:free",
                "OpenRouter / GLM 5.3 (free)",
                "GLM 5.3 (free)",
                Some("OpenRouter"),
            ),
            (
                "openrouter/z-ai/glm-5.3:free",
                "openrouter/z-ai/glm-5.3:free",
                "GLM 5.3 (free)",
                Some("OpenRouter"),
            ),
            (
                "azure/deepseek-v4-flash-0731",
                "Azure / DeepSeek-V4-Flash-0731",
                "DeepSeek V4 Flash",
                Some("Azure"),
            ),
            ("gemini-2.5-pro", "gemini-2.5-pro", "Gemini 2.5 Pro", None),
            (
                "gemini-3.1-pro-preview-customtools",
                "gemini-3.1-pro-preview",
                "Gemini 3.1 Pro Preview",
                None,
            ),
            ("auto", "Auto", "Auto", None),
            ("o3-mini", "o3-mini", "o3 Mini", None),
            (
                "google/gemini-2.5-flash-2025-06-17",
                "",
                "Gemini 2.5 Flash",
                Some("Google"),
            ),
            (
                "azure/fw-nemotron-lightning-3.5-30b-a3b",
                "Azure / FW-Nemotron-Lightning-3.5-30B-A3B",
                "FW Nemotron Lightning 3.5 30B A3B",
                Some("Azure"),
            ),
        ];
        for (id, name, label, upstream) in cases {
            let (l, u) = display_name(id, name);
            assert_eq!(l, label, "{id} / {name}");
            assert_eq!(u.as_deref(), upstream, "{id}");
        }
        let c = AcpModelCatalog {
            models: vec![AcpModel {
                id: "azure/gpt-6-sol".into(),
                name: "Azure / GPT-6 Sol".into(),
            }],
            current: None,
            control: AcpModelControl::SetModel,
        };
        let d = descriptors(&c, &[]);
        assert_eq!(
            d[0].id, "azure/gpt-6-sol",
            "the full id stays for selection"
        );
        assert_eq!(d[0].label, "GPT-6 Sol");
        assert_eq!(d[0].upstream.as_deref(), Some("Azure"));
    }

    #[test]
    fn names_that_collide_get_back_their_tag() {
        let m = |id: &str, name: &str| AcpModel {
            id: id.into(),
            name: name.into(),
        };
        let c = AcpModelCatalog {
            models: vec![
                m("azure/deepseek-v4.1-flash", "Azure / DeepSeek V4.1 Flash"),
                m(
                    "azure/deepseek-v4.1-flash-1017",
                    "Azure / DeepSeek V4.1 Flash (Azure)",
                ),
                m("azure/kimi-k3.1-pro", "Azure / Kimi K3.1 Pro"),
                m("azure/Kimi-K3.1-Pro", "Azure / Kimi K3.1 Pro"),
                m(
                    "openrouter/deepseek/deepseek-v4.1-flash",
                    "OpenRouter / DeepSeek V4.1 Flash",
                ),
                m(
                    "azure/DeepSeek-V4.1-Flash-1017",
                    "Azure / DeepSeek V4.1 Flash",
                ),
            ],
            current: None,
            control: AcpModelControl::SetModel,
        };
        let labels: Vec<String> = descriptors(&c, &[]).into_iter().map(|d| d.label).collect();
        assert_eq!(
            labels,
            [
                "DeepSeek V4.1 Flash",
                "DeepSeek V4.1 Flash 1017",
                "Kimi K3.1 Pro",
                "Kimi K3.1 Pro (Kimi-K3.1-Pro)",
                "DeepSeek V4.1 Flash",
                "DeepSeek V4.1 Flash (DeepSeek-V4.1-Flash-1017)",
            ],
            "the same name under another upstream stays short"
        );
    }

    #[test]
    fn auth_error_is_a_sign_in() {
        assert!(is_auth_error(
            &json!({ "code": -32000, "message": "Authentication required" })
        ));
        assert!(!is_auth_error(
            &json!({ "code": -32603, "message": "Internal error" })
        ));
    }

    #[tokio::test]
    async fn missing_binary_is_no_reply() {
        let out = probe_outcome(
            "fondation-no-such-acp-agent-7f3a",
            &[],
            &std::env::temp_dir(),
        )
        .await;
        assert_eq!(out, ProbeOutcome::NoReply);
    }

    #[test]
    fn opencode_retry_notice_reads_as_a_status() {
        let msg = json!({ "method": "session/update", "params": { "sessionId": "s", "update": {
            "sessionUpdate": "session_info_update",
            "_meta": { "opencode/retry": { "attempt": 2, "nextRetryAt": 1765000000000u64, "error": "Request timed out" } }
        } } });
        assert_eq!(
            retry_status(&msg, "OpenCode").as_deref(),
            Some("OpenCode is retrying: Request timed out, attempt 2")
        );
        let plain = json!({ "method": "session/update", "params": { "update": { "sessionUpdate": "session_info_update", "title": "x" } } });
        assert!(retry_status(&plain, "OpenCode").is_none());
    }

    #[test]
    fn answer_text_segments_split_by_tool_calls_are_paragraphs() {
        let tool = json!({ "method": "session/update", "params": { "update": { "sessionUpdate": "tool_call", "toolCallId": "1" } } });
        let tool_update = json!({ "method": "session/update", "params": { "update": { "sessionUpdate": "tool_call_update" } } });
        let usage = json!({ "method": "session/update", "params": { "update": { "sessionUpdate": "usage_update" } } });
        assert!(ends_text_segment(&tool));
        assert!(ends_text_segment(&tool_update));
        assert!(!ends_text_segment(&usage));

        let mut acc = String::new();
        // Streaming deltas of one segment are never split, even mid-word or after a period.
        append_answer_chunk(&mut acc, "Je lance ", false);
        append_answer_chunk(&mut acc, "la compilation.", false);
        append_answer_chunk(&mut acc, "La", true);
        append_answer_chunk(&mut acc, " fiche avait", false);
        assert_eq!(acc, "Je lance la compilation.\n\nLa fiche avait");

        // Already a paragraph break, or whitespace around it: one blank line, no more.
        let mut acc = "Fin.\n".to_string();
        append_answer_chunk(&mut acc, " Suite", true);
        assert_eq!(acc, "Fin.\n\nSuite");
        let mut acc = "Fin.\n\n".to_string();
        append_answer_chunk(&mut acc, "Suite", true);
        assert_eq!(acc, "Fin.\n\nSuite");

        // First text of the turn, or an empty chunk: nothing added.
        let mut acc = String::new();
        append_answer_chunk(&mut acc, "Bonjour", true);
        assert_eq!(acc, "Bonjour");
        append_answer_chunk(&mut acc, "", true);
        assert_eq!(acc, "Bonjour");
    }
}
