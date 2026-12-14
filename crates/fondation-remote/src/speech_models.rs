//! Local transcription models of an environment (T3 VoiceModelSection / SettingsVoiceModelsRoute).
//!
//! `GET  /api/speech/models`               catalog with state (available, downloading, verifying, installed)
//! `POST /api/speech/models/{id}/install`  starts the download
//! `POST /api/speech/models/{id}/cancel`   stops a running download
//! `POST /api/speech/models/{id}/select`   makes an installed model the active one
//!
//! Files live in `FONDATION_SPEECH_DIR` (default `~/.fondation/speech-models`). Downloads come from
//! `FONDATION_SPEECH_MODEL_BASE_URL` (default: the whisper.cpp model repository).

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use axum::extract::Path as AxPath;
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde_json::{Value, json};

pub struct CatalogEntry {
    pub id: &'static str,
    pub name: &'static str,
    pub file: &'static str,
    pub size: u64,
    pub description: &'static str,
    pub language: Option<&'static str>,
}

/// Whisper models T3 offers (names and sizes of the ggml files).
pub const CATALOG: &[CatalogEntry] = &[
    CatalogEntry {
        id: "whisper-base-en",
        name: "Whisper Base (English)",
        file: "ggml-base.en.bin",
        size: 147_951_465,
        description: "Fast, English only",
        language: Some("en"),
    },
    CatalogEntry {
        id: "whisper-small",
        name: "Whisper Small",
        file: "ggml-small.bin",
        size: 487_601_967,
        description: "Multilingual",
        language: None,
    },
    CatalogEntry {
        id: "whisper-large-v3-turbo",
        name: "Whisper Large v3 Turbo",
        file: "ggml-large-v3-turbo.bin",
        size: 1_624_555_275,
        description: "Most accurate, multilingual",
        language: None,
    },
];

#[derive(Clone)]
struct Download {
    downloaded: u64,
    size: u64,
    verifying: bool,
    cancel: Arc<tokio::sync::Notify>,
}

fn downloads() -> &'static Mutex<HashMap<String, Download>> {
    static D: OnceLock<Mutex<HashMap<String, Download>>> = OnceLock::new();
    D.get_or_init(Default::default)
}

pub fn models_dir() -> PathBuf {
    if let Ok(p) = std::env::var("FONDATION_SPEECH_DIR") {
        if !p.trim().is_empty() {
            return PathBuf::from(p);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    PathBuf::from(home).join(".fondation").join("speech-models")
}

fn base_url() -> String {
    std::env::var("FONDATION_SPEECH_MODEL_BASE_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "https://huggingface.co/ggerganov/whisper.cpp/resolve/main".into())
        .trim_end_matches('/')
        .to_string()
}

/// Catalog served by this environment: the built-in Whisper models, followed by the entries of
/// `FONDATION_SPEECH_TEST_CATALOG` (a JSON list of `{id, name, file, size, description, language}`)
/// in debug builds or with the `test-faults` feature only, so a robot can show a long model list.
fn catalog() -> &'static [CatalogEntry] {
    static C: OnceLock<Vec<CatalogEntry>> = OnceLock::new();
    C.get_or_init(|| {
        #[allow(unused_mut)]
        let mut all: Vec<CatalogEntry> = CATALOG
            .iter()
            .map(|e| CatalogEntry {
                id: e.id,
                name: e.name,
                file: e.file,
                size: e.size,
                description: e.description,
                language: e.language,
            })
            .collect();
        #[cfg(any(debug_assertions, feature = "test-faults"))]
        if let Ok(path) = std::env::var("FONDATION_SPEECH_TEST_CATALOG") {
            if let Ok(raw) = std::fs::read_to_string(path) {
                all.extend(parse_test_catalog(&raw));
            }
        }
        all
    })
}

#[cfg_attr(
    not(any(debug_assertions, feature = "test-faults", test)),
    allow(dead_code)
)]
fn parse_test_catalog(raw: &str) -> Vec<CatalogEntry> {
    fn leak(s: &str) -> &'static str {
        Box::leak(s.to_string().into_boxed_str())
    }
    let list: Vec<Value> = serde_json::from_str(raw).unwrap_or_default();
    list.iter()
        .filter_map(|v| {
            let id = v["id"].as_str()?;
            let name = v["name"].as_str()?;
            let file = v["file"].as_str()?;
            if file.contains('/') || file.contains("..") {
                return None;
            }
            Some(CatalogEntry {
                id: leak(id),
                name: leak(name),
                file: leak(file),
                size: v["size"].as_u64().unwrap_or(0),
                description: leak(v["description"].as_str().unwrap_or("")),
                language: v["language"].as_str().map(leak),
            })
        })
        .collect()
}

fn entry(id: &str) -> Option<&'static CatalogEntry> {
    catalog().iter().find(|e| e.id == id)
}

fn installed_path(e: &CatalogEntry) -> PathBuf {
    models_dir().join(e.file)
}

fn active_id() -> Option<String> {
    active_id_at(&models_dir())
}

fn active_id_at(dir: &std::path::Path) -> Option<String> {
    std::fs::read_to_string(dir.join("active"))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// Catalog in the T3 shape the clients read.
pub fn catalog_json() -> Value {
    catalog_json_at(&models_dir())
}

pub fn catalog_json_at(dir: &std::path::Path) -> Value {
    let active = active_id_at(dir);
    let running = downloads().lock().clone();
    let models: Vec<Value> = catalog()
        .iter()
        .map(|e| {
            let path = dir.join(e.file);
            let installed = path.exists();
            let mut size = e.size;
            let (state, downloaded) = if let Some(d) = running.get(e.id) {
                if d.size > 0 {
                    size = d.size;
                }
                (
                    if d.verifying {
                        "verifying"
                    } else {
                        "downloading"
                    },
                    Some(d.downloaded),
                )
            } else if installed {
                if let Ok(m) = std::fs::metadata(&path) {
                    size = m.len();
                }
                ("installed", None)
            } else {
                ("available", None)
            };
            json!({
                "id": e.id,
                "name": e.name,
                "size": size,
                "description": e.description,
                "language": e.language,
                "state": state,
                "downloaded": downloaded,
                "active": installed && active.as_deref() == Some(e.id),
            })
        })
        .collect();
    json!({ "models": models })
}

async fn api_list() -> Json<Value> {
    Json(catalog_json())
}

async fn api_install(
    AxPath(id): AxPath<String>,
) -> Result<(StatusCode, Json<Value>), (StatusCode, String)> {
    let e = entry(&id).ok_or((StatusCode::NOT_FOUND, "Unknown model".into()))?;
    if installed_path(e).exists() {
        return Ok((StatusCode::OK, Json(catalog_json())));
    }
    let cancel = Arc::new(tokio::sync::Notify::new());
    {
        let mut map = downloads().lock();
        if map.contains_key(e.id) {
            return Err((StatusCode::CONFLICT, "Download already running".into()));
        }
        map.insert(
            e.id.to_string(),
            Download {
                downloaded: 0,
                size: e.size,
                verifying: false,
                cancel: cancel.clone(),
            },
        );
    }
    let url = format!("{}/{}", base_url(), e.file);
    tokio::spawn(async move {
        let result = tokio::select! {
            r = fetch(e, &url) => r,
            _ = cancel.notified() => Err("cancelled".to_string()),
        };
        if let Err(err) = result {
            tracing::info!(model = e.id, error = %err, "speech_model_download_stopped");
            let _ = std::fs::remove_file(models_dir().join(format!("{}.part", e.file)));
        }
        downloads().lock().remove(e.id);
    });
    Ok((StatusCode::ACCEPTED, Json(catalog_json())))
}

async fn fetch(e: &'static CatalogEntry, url: &str) -> Result<(), String> {
    let dir = models_dir();
    std::fs::create_dir_all(&dir).map_err(|err| err.to_string())?;
    let part = dir.join(format!("{}.part", e.file));
    let mut resp = reqwest::get(url).await.map_err(|err| err.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("HTTP {}", resp.status()));
    }
    if let Some(len) = resp.content_length() {
        if let Some(d) = downloads().lock().get_mut(e.id) {
            d.size = len;
        }
    }
    let mut file = std::fs::File::create(&part).map_err(|err| err.to_string())?;
    while let Some(chunk) = resp.chunk().await.map_err(|err| err.to_string())? {
        std::io::Write::write_all(&mut file, &chunk).map_err(|err| err.to_string())?;
        if let Some(d) = downloads().lock().get_mut(e.id) {
            d.downloaded += chunk.len() as u64;
        }
    }
    if let Some(d) = downloads().lock().get_mut(e.id) {
        d.verifying = true;
    }
    let len = std::fs::metadata(&part)
        .map_err(|err| err.to_string())?
        .len();
    if len == 0 {
        return Err("empty download".into());
    }
    std::fs::rename(&part, installed_path(e)).map_err(|err| err.to_string())?;
    if active_id().is_none() {
        let _ = std::fs::write(dir.join("active"), e.id);
    }
    Ok(())
}

async fn api_cancel(AxPath(id): AxPath<String>) -> Result<Json<Value>, (StatusCode, String)> {
    let d = downloads()
        .lock()
        .get(&id)
        .cloned()
        .ok_or((StatusCode::NOT_FOUND, "No download running".into()))?;
    d.cancel.notify_one();
    downloads().lock().remove(&id);
    Ok(Json(catalog_json()))
}

async fn api_select(AxPath(id): AxPath<String>) -> Result<Json<Value>, (StatusCode, String)> {
    let e = entry(&id).ok_or((StatusCode::NOT_FOUND, "Unknown model".into()))?;
    if !installed_path(e).exists() {
        return Err((StatusCode::CONFLICT, "Model not installed".into()));
    }
    std::fs::write(models_dir().join("active"), e.id)
        .map_err(|err| (StatusCode::INTERNAL_SERVER_ERROR, err.to_string()))?;
    Ok(Json(catalog_json()))
}

pub fn speech_models_router() -> Router {
    Router::new()
        .route("/api/speech/models", get(api_list))
        .route("/api/speech/models/{id}/install", post(api_install))
        .route("/api/speech/models/{id}/cancel", post(api_cancel))
        .route("/api/speech/models/{id}/select", post(api_select))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_reports_installed_and_active_models() {
        let dir = std::env::temp_dir().join(format!("fondation-speech-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("ggml-small.bin"), b"model").unwrap();
        std::fs::write(dir.join("active"), "whisper-small").unwrap();
        let v = catalog_json_at(&dir);
        let models = v["models"].as_array().unwrap();
        assert_eq!(models.len(), catalog().len());
        let small = models.iter().find(|m| m["id"] == "whisper-small").unwrap();
        assert_eq!(small["state"], "installed");
        assert_eq!(small["active"], true);
        assert_eq!(small["size"], 5);
        let base = models
            .iter()
            .find(|m| m["id"] == "whisper-base-en")
            .unwrap();
        assert_eq!(base["state"], "available");
        assert_eq!(base["active"], false);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_catalog_parses_entries_and_refuses_paths() {
        let raw = r#"[{"id":"t1","name":"Test One","file":"t1.bin","size":10,"description":"d"},
                      {"id":"bad","name":"Bad","file":"../x.bin"},{"name":"no id","file":"a.bin"}]"#;
        let list = parse_test_catalog(raw);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, "t1");
        assert_eq!(list[0].size, 10);
        assert!(list[0].language.is_none());
        assert!(parse_test_catalog("not json").is_empty());
    }
}
