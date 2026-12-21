//! Secret providers of an environment.
//!
//! A secret provider is a named 1Password account (`{"kind": "one_password", "label", "account"}`)
//! kept in the KV row `secretProviders` (`{ "<id>": config }`). A provider variable (KV
//! `provider-env.<instance>`, `[{name, value, secret?: {provider, reference}}]`) can point at a
//! secret instead of holding a value: the daemon reads it with `op read --account <account>
//! <reference>` when the provider starts a turn, and gives it to the agent's process environment.
//! Nothing read is stored, logged or returned to the apps: "Check" answers resolved or the
//! error only. Removing a provider unsets the variables that read from it; the secrets
//! themselves are untouched.
//!
//! A variable's own value is not kept in the row either: it lives in the login Keychain and
//! reads mask it (SEC2, [`env_values`]).

pub mod env_values;

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post, put};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::process::Command;

use crate::FondationRuntime;
use crate::device_connectors::password_sources as ps;

pub const KV_KEY: &str = "secretProviders";
const OP_TIMEOUT: Duration = Duration::from_secs(30);

pub fn secret_providers_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/secret-providers", get(api_list))
        .route(
            "/api/secret-providers/{id}",
            put(api_put).delete(api_delete),
        )
        .route("/api/secret-providers/check", post(api_check))
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SecretProviderConfig {
    pub kind: String,
    pub label: String,
    #[serde(default)]
    pub account: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SecretRef {
    pub provider: String,
    pub reference: String,
}

/// `SecretProviderSlug`: 1–64 chars, `[a-zA-Z0-9][a-zA-Z0-9_-]*`.
pub fn valid_id(id: &str) -> bool {
    let mut c = id.chars();
    matches!(c.next(), Some(f) if f.is_ascii_alphanumeric())
        && id.len() <= 64
        && c.all(|ch| ch.is_ascii_alphanumeric() || ch == '_' || ch == '-')
}

/// `SecretReferencePath`: trimmed, non-empty, one line, at most 1024 chars.
pub fn valid_reference(r: &str) -> bool {
    let t = r.trim();
    !t.is_empty() && t.len() <= 1024 && !t.contains(['\r', '\n'])
}

pub fn providers(kv: &impl Fn(&str) -> Option<Value>) -> serde_json::Map<String, Value> {
    kv(KV_KEY)
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

/// Variables that read from `provider`, as `(instance, name)`.
pub fn uses(rows: &[(String, Value)], provider: &str) -> Vec<(String, String)> {
    let mut out = vec![];
    for (key, v) in rows {
        let Some(instance) = key.strip_prefix("provider-env.") else {
            continue;
        };
        for e in v.as_array().into_iter().flatten() {
            if e["secret"]["provider"].as_str() == Some(provider) {
                out.push((
                    instance.to_string(),
                    e["name"].as_str().unwrap_or("").to_string(),
                ));
            }
        }
    }
    out
}

/// The row without its references to `provider` (variable kept, value unset).
pub fn unset_uses(v: &Value, provider: &str) -> Option<Value> {
    let arr = v.as_array()?;
    let mut changed = false;
    let next: Vec<Value> = arr
        .iter()
        .map(|e| {
            if e["secret"]["provider"].as_str() == Some(provider) {
                changed = true;
                json!({ "id": e["id"], "name": e["name"], "value": "" })
            } else {
                e.clone()
            }
        })
        .collect();
    changed.then_some(Value::Array(next))
}

/// `op read --no-newline [--account A] <reference>`. The value never leaves the caller.
pub async fn op_read(op: &Path, account: &str, reference: &str) -> Result<String, String> {
    let mut cmd = Command::new(op);
    cmd.arg("read").arg("--no-newline");
    if !account.trim().is_empty() {
        cmd.arg("--account").arg(account.trim());
    }
    cmd.arg(reference.trim())
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
    let out = tokio::time::timeout(OP_TIMEOUT, cmd.output())
        .await
        .map_err(|_| "op did not answer in time.".to_string())?
        .map_err(|e| e.to_string())?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let line = err
            .lines()
            .find(|l| !l.trim().is_empty())
            .unwrap_or("op could not read the secret.");
        // op prints "[ERROR] 2026/12/14 10:00:00 <message>"; keep the message.
        let msg = match line.trim().strip_prefix("[ERROR]") {
            Some(rest) => rest.trim().splitn(3, ' ').nth(2).unwrap_or(rest).trim(),
            None => line.trim(),
        };
        return Err(msg.to_string());
    }
    String::from_utf8(out.stdout).map_err(|_| "The secret is not text.".into())
}

/// Resolves a secret reference against the configured providers.
pub async fn resolve(
    providers: &serde_json::Map<String, Value>,
    r: &SecretRef,
    op: Option<&Path>,
) -> Result<String, String> {
    let cfg: SecretProviderConfig = providers
        .get(&r.provider)
        .and_then(|v| serde_json::from_value(v.clone()).ok())
        .ok_or_else(|| format!("No secret provider {}.", r.provider))?;
    if cfg.kind != "one_password" {
        return Err(format!("Unsupported provider ({})", cfg.kind));
    }
    let op = op.ok_or("The 1Password CLI (op) is not installed on this environment.")?;
    op_read(op, &cfg.account, &r.reference).await
}

/// Environment of a provider instance: plain values, and secret references read now. A reference
/// that does not resolve is left out (the agent starts without it) and reported in `errors`.
pub async fn provider_env(
    kv: impl Fn(&str) -> Option<Value>,
    instance: &str,
    op: Option<&Path>,
    values: &dyn env_values::ValueStore,
) -> (Vec<(String, String)>, Vec<String>) {
    let Some(rows) = kv(&format!("provider-env.{instance}")) else {
        return (vec![], vec![]);
    };
    let providers = providers(&kv);
    let mut env = vec![];
    let mut errors = vec![];
    for e in rows.as_array().into_iter().flatten() {
        let name = e["name"].as_str().unwrap_or("").trim();
        if name.is_empty() {
            continue;
        }
        if let Ok(r) = serde_json::from_value::<SecretRef>(e["secret"].clone()) {
            match resolve(&providers, &r, op).await {
                Ok(v) => env.push((name.to_string(), v)),
                Err(m) => errors.push(format!("{name}: {m}")),
            }
        } else {
            // A stored value is read from the Keychain now (SEC2), a plain one from the row.
            match env_values::resolve(values, e) {
                Ok(Some(v)) => env.push((name.to_string(), v)),
                Ok(None) => {}
                Err(m) => errors.push(format!("{name}: {m}")),
            }
        }
    }
    (env, errors)
}

/// [`provider_env`] of a provider instance of this daemon: its KV rows, `op`, its value store.
pub(crate) async fn provider_env_of(
    rt: &FondationRuntime,
    instance: &str,
) -> (Vec<(String, String)>, Vec<String>) {
    let values = env_values::store_for(rt.store.data_dir());
    provider_env(
        |k| rt.store.get_kv(k).ok().flatten(),
        instance,
        ps::find_op().as_deref(),
        values.as_ref(),
    )
    .await
}

/// `PUT /api/kv/{key}`: saves the value and returns what a read of it returns. A
/// `provider-env.*` row keeps references only, its values go to the Keychain (SEC2).
pub(crate) fn put_kv(
    rt: &FondationRuntime,
    key: &str,
    value: Value,
) -> Result<Value, (StatusCode, String)> {
    let internal = |e: String| (StatusCode::INTERNAL_SERVER_ERROR, e);
    if !key.starts_with(env_values::KV_PREFIX) {
        rt.store
            .put_kv(key, &value, crate::now_ms())
            .map_err(|e| internal(e.to_string()))?;
        return Ok(value);
    }
    let values = env_values::store_for(rt.store.data_dir());
    let old = rt.store.get_kv(key).ok().flatten();
    let (rows, dropped) = env_values::prepare(values.as_ref(), old.as_ref(), value)
        .map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    rt.store
        .put_kv(key, &rows, crate::now_ms())
        .map_err(|e| internal(e.to_string()))?;
    for r in dropped {
        if let Err(e) = values.delete(&r) {
            tracing::warn!(key, error = %e, "provider_env_value_not_deleted");
        }
    }
    Ok(env_values::masked(key, rows))
}

/// `DELETE /api/kv/{key}` of a `provider-env.*` row: its stored values go with it.
pub(crate) fn forget_kv(rt: &FondationRuntime, key: &str) {
    if !key.starts_with(env_values::KV_PREFIX) {
        return;
    }
    let Some(row) = rt.store.get_kv(key).ok().flatten() else {
        return;
    };
    let values = env_values::store_for(rt.store.data_dir());
    for r in env_values::references(&row) {
        if let Err(e) = values.delete(&r) {
            tracing::warn!(key, error = %e, "provider_env_value_not_deleted");
        }
    }
}

fn kv_reader(rt: &FondationRuntime) -> impl Fn(&str) -> Option<Value> + '_ {
    move |k| rt.store.get_kv(k).ok().flatten()
}

fn env_rows(rt: &FondationRuntime) -> Vec<(String, Value)> {
    rt.store.list_kv_prefix("provider-env.").unwrap_or_default()
}

async fn api_list(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let rows = env_rows(&rt);
    let list: Vec<Value> = providers(&kv_reader(&rt))
        .into_iter()
        .map(|(id, cfg)| {
            let uses: Vec<Value> = uses(&rows, &id)
                .into_iter()
                .map(|(i, n)| json!({ "instance": i, "name": n }))
                .collect();
            json!({ "id": id, "config": cfg, "uses": uses })
        })
        .collect();
    Json(json!({ "providers": list, "op_installed": ps::find_op().is_some() }))
}

async fn api_put(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
    Json(cfg): Json<SecretProviderConfig>,
) -> Result<Json<Value>, (StatusCode, String)> {
    if !valid_id(&id) {
        return Err((
            StatusCode::BAD_REQUEST,
            "Use letters, digits, - and _.".into(),
        ));
    }
    if cfg.label.trim().is_empty() || cfg.label.len() > 64 {
        return Err((StatusCode::BAD_REQUEST, "Enter a name.".into()));
    }
    if cfg.kind == "one_password" && (cfg.account.trim().is_empty() || cfg.account.len() > 253) {
        return Err((
            StatusCode::BAD_REQUEST,
            "Enter the 1Password account.".into(),
        ));
    }
    let mut all = providers(&kv_reader(&rt));
    all.insert(id, serde_json::to_value(&cfg).unwrap_or_default());
    rt.store
        .put_kv(KV_KEY, &Value::Object(all), crate::now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "ok": true })))
}

async fn api_delete(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let mut all = providers(&kv_reader(&rt));
    all.remove(&id);
    let now = crate::now_ms();
    rt.store
        .put_kv(KV_KEY, &Value::Object(all), now)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let mut unset = vec![];
    for (key, v) in env_rows(&rt) {
        if let Some(next) = unset_uses(&v, &id) {
            let _ = rt.store.put_kv(&key, &next, now);
            unset.push(key);
        }
    }
    Ok(Json(json!({ "unset": unset })))
}

#[derive(Deserialize)]
struct CheckBody {
    provider: String,
    reference: String,
}

/// "Check that the secret resolves": resolved or the error, never the value.
async fn api_check(
    State(rt): State<Arc<FondationRuntime>>,
    Json(b): Json<CheckBody>,
) -> Json<Value> {
    if !valid_reference(&b.reference) {
        return Json(json!({ "status": "failed", "detail": "Enter a valid secret reference." }));
    }
    let providers = providers(&kv_reader(&rt));
    let r = SecretRef {
        provider: b.provider,
        reference: b.reference,
    };
    match resolve(&providers, &r, ps::find_op().as_deref()).await {
        Ok(_) => Json(json!({ "status": "resolved" })),
        Err(detail) => Json(json!({ "status": "failed", "detail": detail })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // `op` stand-in: a shell script, so the tests that run it are Unix only.
    #[cfg(unix)]
    fn fake_op(dir: &Path) -> std::path::PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let p = dir.join("op");
        std::fs::write(
            &p,
            "#!/bin/sh\n# op read --no-newline --account ACCT REF\n[ \"$4\" = \"acme.1password.com\" ] || { echo '[ERROR] 2026/12/14 10:00:00 account not found' >&2; exit 1; }\n[ \"$5\" = \"op://Dev/api/key\" ] && printf 'v-42' && exit 0\necho '[ERROR] 2026/12/14 10:00:00 could not find item' >&2; exit 1\n",
        )
        .unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    }

    #[cfg(unix)]
    fn dir() -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("secretprov_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn ids_and_references_follow_the_rules() {
        assert!(valid_id("1Password"));
        assert!(valid_id("work_acct-2"));
        assert!(!valid_id("-x"));
        assert!(!valid_id("a b"));
        assert!(valid_reference("op://Dev/api/key"));
        assert!(!valid_reference("  "));
        assert!(!valid_reference("a\nb"));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn resolves_with_the_account_and_reports_op_errors() {
        let d = dir();
        let op = fake_op(&d);
        let mut providers = serde_json::Map::new();
        providers.insert(
            "work".into(),
            json!({"kind": "one_password", "label": "Work", "account": "acme.1password.com"}),
        );
        providers.insert(
            "bad".into(),
            json!({"kind": "vault9", "label": "X", "account": ""}),
        );
        let r = |p: &str, r: &str| SecretRef {
            provider: p.into(),
            reference: r.into(),
        };
        assert_eq!(
            resolve(&providers, &r("work", "op://Dev/api/key"), Some(&op))
                .await
                .unwrap(),
            "v-42"
        );
        assert_eq!(
            resolve(&providers, &r("work", "op://Dev/none"), Some(&op))
                .await
                .unwrap_err(),
            "could not find item"
        );
        assert_eq!(
            resolve(&providers, &r("bad", "x"), Some(&op))
                .await
                .unwrap_err(),
            "Unsupported provider (vault9)"
        );
        assert!(
            resolve(&providers, &r("work", "x"), None)
                .await
                .unwrap_err()
                .contains("not installed")
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn provider_env_mixes_values_and_secrets_and_skips_failures() {
        let d = dir();
        let op = fake_op(&d);
        let kv = |k: &str| match k {
            "secretProviders" => Some(
                json!({"work": {"kind": "one_password", "label": "Work", "account": "acme.1password.com"}}),
            ),
            "provider-env.codex" => Some(json!([
                {"name": "PLAIN", "value": "1"},
                {"name": "API_KEY", "value": "", "secret": {"provider": "work", "reference": "op://Dev/api/key"}},
                {"name": "MISSING", "value": "", "secret": {"provider": "work", "reference": "op://Dev/none"}},
                {"name": " ", "value": "ignored"}
            ])),
            _ => None,
        };
        let values = env_values::FileStore::new(d.join(env_values::FILE_NAME));
        let (env, errors) = provider_env(kv, "codex", Some(&op), &values).await;
        assert_eq!(
            env,
            vec![
                ("PLAIN".into(), "1".into()),
                ("API_KEY".into(), "v-42".into())
            ]
        );
        assert_eq!(errors, vec!["MISSING: could not find item".to_string()]);
    }

    #[test]
    fn removing_a_provider_unsets_only_its_variables() {
        let row = json!([
            {"id": "a", "name": "API_KEY", "value": "", "secret": {"provider": "work", "reference": "op://x"}},
            {"id": "b", "name": "OTHER", "value": "keep"}
        ]);
        let rows = vec![("provider-env.codex".to_string(), row.clone())];
        assert_eq!(
            uses(&rows, "work"),
            vec![("codex".into(), "API_KEY".into())]
        );
        let next = unset_uses(&row, "work").unwrap();
        assert_eq!(next[0], json!({"id": "a", "name": "API_KEY", "value": ""}));
        assert_eq!(next[1]["value"], "keep");
        assert!(unset_uses(&row, "personal").is_none());
    }
}
