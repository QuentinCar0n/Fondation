//! Usage limit sources (T3 Settings > Providers > Usage providers, `UsageLimitSources.ts`).
//!
//! KV row `usageLimitSources`: `{ "<id>": { kind: "cliproxy" | "http", label?, url,
//! managementKey: "<key>" | {provider, reference}, enabled } }`. The key stays on this
//! environment: the list route only says whether one is set.
//!
//! * `http`: `GET <url>` (bearer optional, no redirects, 10 s, 1 MiB) answering
//!   `{"version": 1, "accounts": [{id, label, providerInstanceId?, windows: [...]}]}`.
//! * `cliproxy`: `GET <hub>/v0/management/auth-files` with the management key, listing the
//!   accounts the hub pools. Fondation shows the accounts; per-account quota windows (which the
//!   hub reads by calling each provider's usage API) are not read here.

use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, put};
use axum::{Json, Router};
use serde_json::{Value, json};

use crate::FondationRuntime;
use crate::secret_providers;

pub const KV_KEY: &str = "usageLimitSources";
const HTTP_TIMEOUT: Duration = Duration::from_secs(10);
const HUB_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_BYTES: usize = 1024 * 1024;

pub fn usage_limit_sources_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/usage-limit-sources", get(api_list))
        .route("/api/usage-limit-sources/read", get(api_read))
        .route(
            "/api/usage-limit-sources/{id}",
            put(api_put).delete(api_delete),
        )
}

/// Management endpoint of a hub: the web panel URL (`…/management.html`) is accepted too.
pub fn hub_endpoint(url: &str, path: &str) -> Option<String> {
    let u = reqwest::Url::parse(url.trim()).ok()?;
    if !matches!(u.scheme(), "http" | "https") {
        return None;
    }
    let mut base = u.clone();
    let p = u.path();
    let trimmed = p
        .strip_suffix("/management.html")
        .or_else(|| p.strip_suffix("/MANAGEMENT.HTML"))
        .unwrap_or(p)
        .trim_end_matches('/');
    base.set_path(&format!("{trimmed}/v0/management/{path}"));
    base.set_query(None);
    Some(base.to_string())
}

/// T3 `sourceLabel`: the label, else the host name.
pub fn label_of(id: &str, cfg: &Value) -> String {
    cfg["label"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| {
            reqwest::Url::parse(cfg["url"].as_str().unwrap_or(""))
                .ok()
                .and_then(|u| u.host_str().map(String::from))
        })
        .unwrap_or_else(|| id.to_string())
}

fn valid_http_url(url: &str) -> bool {
    reqwest::Url::parse(url.trim())
        .map(|u| {
            matches!(u.scheme(), "http" | "https")
                && u.username().is_empty()
                && u.password().is_none()
        })
        .unwrap_or(false)
}

fn client(timeout: Duration) -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(timeout)
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap_or_default()
}

async fn get_json(url: &str, bearer: &str, timeout: Duration) -> Result<Value, String> {
    let mut req = client(timeout)
        .get(url)
        .header("Accept", "application/json");
    if !bearer.is_empty() {
        req = req.bearer_auth(bearer);
    }
    let resp = req.send().await.map_err(|e| {
        if e.is_timeout() {
            "The source did not answer in time.".to_string()
        } else {
            "Could not reach the source.".to_string()
        }
    })?;
    let status = resp.status();
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
        return Err("The key was refused.".into());
    }
    if !status.is_success() {
        return Err(format!("The source answered {}.", status.as_u16()));
    }
    let bytes = resp
        .bytes()
        .await
        .map_err(|_| "Could not read the answer.".to_string())?;
    if bytes.len() > MAX_BYTES {
        return Err("The answer exceeds 1 MiB.".into());
    }
    serde_json::from_slice(&bytes).map_err(|_| "The answer is not JSON.".into())
}

/// `{version: 1, accounts}` with each account's `id`, `label` and `windows`.
pub fn decode_http_quota(v: &Value) -> Option<Vec<Value>> {
    if v["version"].as_i64() != Some(1) {
        return None;
    }
    let accounts = v["accounts"].as_array()?;
    let mut out = vec![];
    for a in accounts {
        let id = a["id"].as_str().map(str::trim).filter(|s| !s.is_empty())?;
        let label = a["label"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())?;
        let windows: Vec<Value> = a["windows"]
            .as_array()?
            .iter()
            .filter_map(|w| {
                Some(json!({
                    "id": w["id"].as_str()?,
                    "kind": w["kind"].as_str().unwrap_or(""),
                    "label": w["label"].as_str().unwrap_or(""),
                    "usedPercent": w["usedPercent"].as_f64()?,
                    "resetsAt": w["resetsAt"].clone(),
                }))
            })
            .collect();
        out.push(json!({
            "id": id,
            "label": label,
            "providerInstanceId": a["providerInstanceId"].clone(),
            "windows": windows,
        }));
    }
    Some(out)
}

/// Accounts of a hub (`auth-files`): provider, email and whether it is enabled.
pub fn decode_auth_files(v: &Value) -> Option<Vec<Value>> {
    Some(
        v["files"]
            .as_array()?
            .iter()
            .filter_map(|f| {
                Some(json!({
                    "id": f["id"].as_str()?,
                    "provider": f["provider"].as_str()?,
                    "email": f["email"].clone(),
                    "disabled": f["disabled"].as_bool().unwrap_or(false),
                    "plan": f["id_token"]["plan_type"].as_str().or(f["id_token"]["chatgpt_plan_type"].as_str()),
                }))
            })
            .collect(),
    )
}

async fn management_key(rt: &FondationRuntime, cfg: &Value) -> Result<String, String> {
    match &cfg["managementKey"] {
        Value::String(s) => Ok(s.trim().to_string()),
        Value::Object(_) => {
            let r: secret_providers::SecretRef =
                serde_json::from_value(cfg["managementKey"].clone()).map_err(|_| {
                    "Could not read the management key from its secret provider.".to_string()
                })?;
            let providers =
                secret_providers::providers(&|k: &str| rt.store.get_kv(k).ok().flatten());
            secret_providers::resolve(
                &providers,
                &r,
                crate::device_connectors::password_sources::find_op().as_deref(),
            )
            .await
            .map_err(|_| "Could not read the management key from its secret provider.".to_string())
        }
        _ => Ok(String::new()),
    }
}

/// Reads one source. Never returns the key.
pub async fn read_source(id: &str, cfg: &Value, key: Result<String, String>) -> Value {
    let kind = cfg["kind"].as_str().unwrap_or("cliproxy");
    let url = cfg["url"].as_str().unwrap_or("").trim().to_string();
    let mut snap = json!({
        "id": id,
        "kind": kind,
        "label": label_of(id, cfg),
        "checkedAt": crate::now_ms(),
        "accounts": [],
    });
    let key = match key {
        Ok(k) => k,
        Err(e) => {
            snap["error"] = json!(e);
            return snap;
        }
    };
    if kind == "http" {
        if !valid_http_url(&url) {
            snap["error"] = json!("Invalid HTTP quota source URL.");
            return snap;
        }
        match get_json(&url, &key, HTTP_TIMEOUT)
            .await
            .ok()
            .as_ref()
            .and_then(decode_http_quota)
        {
            Some(accounts) => snap["quotaAccounts"] = Value::Array(accounts),
            None => snap["error"] = json!("Could not read the HTTP quota source."),
        }
        return snap;
    }
    if key.is_empty() {
        snap["error"] = json!("No management key configured.");
        return snap;
    }
    let Some(endpoint) = hub_endpoint(&url, "auth-files") else {
        snap["error"] = json!("The hub URL is not valid.");
        return snap;
    };
    match get_json(&endpoint, &key, HUB_TIMEOUT).await {
        Ok(v) => match decode_auth_files(&v) {
            Some(a) => snap["accounts"] = Value::Array(a),
            None => snap["error"] = json!("The hub answered in an unknown format."),
        },
        Err(e) => snap["error"] = json!(e),
    }
    snap
}

fn sources(rt: &FondationRuntime) -> serde_json::Map<String, Value> {
    rt.store
        .get_kv(KV_KEY)
        .ok()
        .flatten()
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

async fn api_list(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let list: Vec<Value> = sources(&rt)
        .into_iter()
        .map(|(id, c)| {
            json!({
                "id": id,
                "kind": c["kind"],
                "label": label_of(&id, &c),
                "url": c["url"],
                "enabled": c["enabled"].as_bool().unwrap_or(true),
                "has_key": match &c["managementKey"] { Value::String(s) => !s.is_empty(), Value::Object(_) => true, _ => false },
                "key_secret": c["managementKey"].get("provider").cloned(),
            })
        })
        .collect();
    Json(json!({ "sources": list }))
}

async fn api_read(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let mut out = vec![];
    for (id, cfg) in sources(&rt) {
        if !cfg["enabled"].as_bool().unwrap_or(true) {
            continue;
        }
        let key = management_key(&rt, &cfg).await;
        out.push(read_source(&id, &cfg, key).await);
    }
    Json(json!({ "sources": out }))
}

async fn api_put(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
    Json(mut body): Json<Value>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if !secret_providers::valid_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "Invalid source id.".into()));
    }
    let kind = body["kind"].as_str().unwrap_or("").to_string();
    let url = body["url"].as_str().unwrap_or("").trim().to_string();
    match kind.as_str() {
        "http" if !valid_http_url(&url) => {
            return Err((
                StatusCode::BAD_REQUEST,
                "Invalid HTTP quota source URL.".into(),
            ));
        }
        "cliproxy" if hub_endpoint(&url, "auth-files").is_none() => {
            return Err((StatusCode::BAD_REQUEST, "The hub URL is not valid.".into()));
        }
        "http" | "cliproxy" => {}
        _ => return Err((StatusCode::BAD_REQUEST, "Unknown source kind.".into())),
    }
    let mut all = sources(&rt);
    // Missing key on update keeps the stored one (T3 keeps a redaction marker).
    if body.get("managementKey").is_none()
        && let Some(prev) = all.get(&id)
    {
        body["managementKey"] = prev["managementKey"].clone();
    }
    if kind == "cliproxy"
        && !matches!(&body["managementKey"], Value::String(s) if !s.is_empty())
        && !body["managementKey"].is_object()
    {
        return Err((StatusCode::BAD_REQUEST, "Enter the management key.".into()));
    }
    body["url"] = json!(url);
    if body.get("enabled").is_none() {
        body["enabled"] = json!(true);
    }
    all.insert(id, body);
    rt.store
        .put_kv(KV_KEY, &Value::Object(all), crate::now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "ok": true })))
}

async fn api_delete(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let mut all = sources(&rt);
    all.remove(&id);
    rt.store
        .put_kv(KV_KEY, &Value::Object(all), crate::now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "ok": true })))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderMap;

    async fn mock() -> String {
        async fn quota(h: HeaderMap) -> (StatusCode, Json<Value>) {
            if h.get("authorization").and_then(|v| v.to_str().ok()) != Some("Bearer tok") {
                return (StatusCode::UNAUTHORIZED, Json(json!({})));
            }
            (
                StatusCode::OK,
                Json(json!({"version": 1, "accounts": [
                    {"id": "a1", "label": "Team", "windows": [{"id": "5h", "kind": "session", "label": "5 hours", "usedPercent": 42.5, "resetsAt": null}]},
                ]})),
            )
        }
        async fn files(h: HeaderMap) -> (StatusCode, Json<Value>) {
            if h.get("authorization").and_then(|v| v.to_str().ok()) != Some("Bearer mgmt") {
                return (StatusCode::UNAUTHORIZED, Json(json!({})));
            }
            (
                StatusCode::OK,
                Json(json!({"files": [
                    {"id": "codex-1.json", "auth_index": "0", "provider": "codex", "email": "a@x.dev", "id_token": {"plan_type": "pro"}},
                    {"id": "claude-1.json", "auth_index": "1", "provider": "claude", "disabled": true},
                ]})),
            )
        }
        let app = Router::new()
            .route("/quota", get(quota))
            .route("/hub/v0/management/auth-files", get(files));
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
        format!("http://{addr}")
    }

    #[test]
    fn hub_endpoint_accepts_the_panel_url() {
        assert_eq!(
            hub_endpoint("https://h.ts.net:8318", "auth-files").unwrap(),
            "https://h.ts.net:8318/v0/management/auth-files"
        );
        assert_eq!(
            hub_endpoint("https://h.ts.net/hub/management.html", "auth-files").unwrap(),
            "https://h.ts.net/hub/v0/management/auth-files"
        );
        assert!(hub_endpoint("ftp://x", "auth-files").is_none());
        assert_eq!(
            label_of("id", &json!({"url": "https://hub.example.ts.net:8318"})),
            "hub.example.ts.net"
        );
        assert_eq!(
            label_of("id", &json!({"url": "https://h", "label": " Home "})),
            "Home"
        );
    }

    #[tokio::test]
    async fn reads_http_quota_and_hub_accounts_from_a_local_server() {
        let base = mock().await;
        let http = json!({"kind": "http", "url": format!("{base}/quota")});
        let s = read_source("q", &http, Ok("tok".into())).await;
        assert_eq!(s["quotaAccounts"][0]["windows"][0]["usedPercent"], 42.5);
        assert!(s.get("error").is_none());
        let refused = read_source("q", &http, Ok("bad".into())).await;
        assert_eq!(refused["error"], "Could not read the HTTP quota source.");

        let hub = json!({"kind": "cliproxy", "url": format!("{base}/hub/management.html"), "label": "Hub"});
        let s = read_source("h", &hub, Ok("mgmt".into())).await;
        assert_eq!(s["label"], "Hub");
        assert_eq!(s["accounts"].as_array().unwrap().len(), 2);
        assert_eq!(s["accounts"][0]["plan"], "pro");
        assert_eq!(s["accounts"][1]["disabled"], true);
        assert_eq!(
            read_source("h", &hub, Ok("nope".into())).await["error"],
            "The key was refused."
        );
        assert_eq!(
            read_source("h", &hub, Ok(String::new())).await["error"],
            "No management key configured."
        );
    }

    #[test]
    fn rejects_malformed_quota_answers() {
        assert!(decode_http_quota(&json!({"version": 2, "accounts": []})).is_none());
        assert!(
            decode_http_quota(
                &json!({"version": 1, "accounts": [{"id": "", "label": "x", "windows": []}]})
            )
            .is_none()
        );
        assert_eq!(
            decode_http_quota(&json!({"version": 1, "accounts": []}))
                .unwrap()
                .len(),
            0
        );
    }
}

/// Text generators (T3 Settings > Providers > Text generators): an OpenAI-compatible base URL
/// and key. `POST /api/text-generators/models {baseUrl, apiKey?}` lists its models
/// (`GET <base>/models`) without sending any prompt; the key is only used for that call.
pub fn text_generators_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/api/text-generators/models",
        axum::routing::post(api_generator_models),
    )
}

pub async fn list_generator_models(base_url: &str, api_key: &str) -> Result<Vec<String>, String> {
    let base = base_url.trim().trim_end_matches('/');
    if !valid_http_url(base) {
        return Err("Enter a valid base URL.".into());
    }
    let v = get_json(&format!("{base}/models"), api_key.trim(), HUB_TIMEOUT).await?;
    let mut ids: Vec<String> = v["data"]
        .as_array()
        .or_else(|| v["models"].as_array())
        .ok_or("The model list couldn't load.")?
        .iter()
        .filter_map(|m| m["id"].as_str().or(m["name"].as_str()).map(String::from))
        .collect();
    ids.sort();
    ids.dedup();
    Ok(ids)
}

async fn api_generator_models(
    State(rt): State<Arc<FondationRuntime>>,
    Json(b): Json<Value>,
) -> Json<Value> {
    let key = match &b["apiKey"] {
        Value::Object(_) => management_key(&rt, &json!({ "managementKey": b["apiKey"] })).await,
        Value::String(s) => Ok(s.clone()),
        _ => Ok(String::new()),
    };
    let key = match key {
        Ok(k) => k,
        Err(_) => {
            return Json(
                json!({ "error": "Could not read the API key from its secret provider." }),
            );
        }
    };
    match list_generator_models(b["baseUrl"].as_str().unwrap_or(""), &key).await {
        Ok(models) => Json(json!({ "models": models })),
        Err(e) => Json(json!({ "error": e })),
    }
}

#[cfg(test)]
mod generator_tests {
    use super::*;

    #[tokio::test]
    async fn lists_openai_compatible_models_without_a_prompt() {
        async fn models(h: axum::http::HeaderMap) -> (StatusCode, Json<Value>) {
            if h.get("authorization").and_then(|v| v.to_str().ok()) != Some("Bearer sk-test") {
                return (StatusCode::UNAUTHORIZED, Json(json!({})));
            }
            (
                StatusCode::OK,
                Json(
                    json!({"object": "list", "data": [{"id": "qwen3"}, {"id": "llama4"}, {"id": "qwen3"}]}),
                ),
            )
        }
        let app = Router::new().route("/v1/models", get(models));
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
        let base = format!("http://{addr}/v1/");
        assert_eq!(
            list_generator_models(&base, "sk-test").await.unwrap(),
            vec!["llama4", "qwen3"]
        );
        assert_eq!(
            list_generator_models(&base, "").await.unwrap_err(),
            "The key was refused."
        );
        assert_eq!(
            list_generator_models("nope", "").await.unwrap_err(),
            "Enter a valid base URL."
        );
    }
}
