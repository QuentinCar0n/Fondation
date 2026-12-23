//! Local transcription models of an environment.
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

/// Speed and French / English quality shown by the model manager (measured on Apple Silicon).
pub struct ModelInfo {
    pub speed: &'static str,
    pub quality_fr: &'static str,
    pub quality_en: &'static str,
    pub recommended: bool,
}

pub fn model_info(id: &str) -> ModelInfo {
    let (speed, quality_fr, quality_en, recommended) = match id {
        "whisper-tiny" => ("Fastest", "Low", "Fair", false),
        "whisper-base" => ("Very fast", "Fair", "Good", false),
        "whisper-base-en" => ("Very fast", "None", "Good", false),
        "whisper-small" => ("Fast", "Good", "Very good", false),
        "whisper-large-v3-turbo-q5" => ("Fast", "Very good", "Excellent", false),
        "whisper-large-v3-turbo" => ("Fast", "Excellent", "Excellent", true),
        _ => ("", "", "", false),
    };
    ModelInfo {
        speed,
        quality_fr,
        quality_en,
        recommended,
    }
}

/// Whisper models (ggml files of the whisper.cpp repository).
pub const CATALOG: &[CatalogEntry] = &[
    CatalogEntry {
        id: "whisper-large-v3-turbo",
        name: "Whisper Large v3 Turbo",
        file: "ggml-large-v3-turbo.bin",
        size: 1_624_555_275,
        description: "Recommended. Most accurate, multilingual",
        language: None,
    },
    CatalogEntry {
        id: "whisper-large-v3-turbo-q5",
        name: "Whisper Large v3 Turbo (compressed)",
        file: "ggml-large-v3-turbo-q5_0.bin",
        size: 574_041_195,
        description: "Nearly as accurate, a third of the size",
        language: None,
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
        id: "whisper-base",
        name: "Whisper Base",
        file: "ggml-base.bin",
        size: 147_951_465,
        description: "Multilingual, quick",
        language: None,
    },
    CatalogEntry {
        id: "whisper-base-en",
        name: "Whisper Base (English)",
        file: "ggml-base.en.bin",
        size: 147_964_211,
        description: "Fast, English only",
        language: Some("en"),
    },
    CatalogEntry {
        id: "whisper-tiny",
        name: "Whisper Tiny",
        file: "ggml-tiny.bin",
        size: 77_691_713,
        description: "Smallest, lowest accuracy",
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

/// Models whose last download stopped on an error (not a cancel), reported as `failed`.
fn failed_downloads() -> &'static Mutex<std::collections::HashSet<String>> {
    static F: OnceLock<Mutex<std::collections::HashSet<String>>> = OnceLock::new();
    F.get_or_init(Default::default)
}

pub fn models_dir() -> PathBuf {
    if let Ok(p) = std::env::var("FONDATION_SPEECH_DIR")
        && !p.trim().is_empty()
    {
        return PathBuf::from(p);
    }
    // Unix: as always, a HOME that is not UTF-8 falls back to /tmp.
    #[cfg(not(windows))]
    let home = PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| "/tmp".into()));
    #[cfg(windows)]
    let home = fondation_platform::paths::home_dir_or("/tmp");
    home.join(".fondation").join("speech-models")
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
        if let Ok(path) = std::env::var("FONDATION_SPEECH_TEST_CATALOG")
            && let Ok(raw) = std::fs::read_to_string(path)
        {
            all.extend(parse_test_catalog(&raw));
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

// ── Models already on disk ──

/// A model file the person pointed at. The file stays where it is; unlinking never deletes it.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct LinkedModel {
    pub id: String,
    pub name: String,
    pub path: PathBuf,
}

fn linked_at(dir: &std::path::Path) -> Vec<LinkedModel> {
    std::fs::read_to_string(dir.join("linked.json"))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn save_linked_at(dir: &std::path::Path, list: &[LinkedModel]) -> Result<(), String> {
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let raw = serde_json::to_string_pretty(list).map_err(|e| e.to_string())?;
    std::fs::write(dir.join("linked.json"), raw).map_err(|e| e.to_string())
}

/// True when the file starts like a whisper.cpp model (ggml or GGUF container).
fn looks_like_model(path: &std::path::Path) -> bool {
    use std::io::Read;
    let mut head = [0u8; 4];
    std::fs::File::open(path)
        .and_then(|mut f| f.read_exact(&mut head))
        .is_ok()
        && [b"lmgg", b"GGUF", b"ggjt", b"ggml", b"tjgg"].contains(&&head)
}

/// Resolves a pasted file or folder path to the model file it names: the file itself, or the
/// largest model file directly inside the folder.
pub fn resolve_model_path(raw: &str) -> Result<PathBuf, String> {
    let raw = raw.trim();
    if raw.is_empty() {
        return Err("Enter a model file or folder path.".into());
    }
    let expanded = if let Some(rest) = fondation_platform::paths::strip_home_prefix(raw) {
        PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(rest)
    } else {
        PathBuf::from(raw)
    };
    if !expanded.is_absolute() {
        return Err("Use an absolute path.".into());
    }
    let home: Vec<PathBuf> = fondation_platform::paths::home_dir().into_iter().collect();
    fondation_platform::drive_path::check(&expanded, &home)
        .map_err(|e| format!("This path cannot be used: {e}."))?;
    let meta =
        std::fs::metadata(&expanded).map_err(|_| "Nothing exists at that path.".to_string())?;
    if meta.is_file() {
        return if looks_like_model(&expanded) {
            Ok(expanded)
        } else {
            Err("That file is not a Whisper model.".into())
        };
    }
    let mut best: Option<(u64, PathBuf)> = None;
    for e in std::fs::read_dir(&expanded)
        .map_err(|e| e.to_string())?
        .flatten()
    {
        let p = e.path();
        let len = e.metadata().map(|m| m.len()).unwrap_or(0);
        if p.is_file() && looks_like_model(&p) && best.as_ref().is_none_or(|(l, _)| len > *l) {
            best = Some((len, p));
        }
    }
    best.map(|(_, p)| p)
        .ok_or_else(|| "That folder has no Whisper model file.".into())
}

/// Links `raw` in `dir` and makes it the active model. Linking the same file twice reuses its id.
pub fn link_at(dir: &std::path::Path, raw: &str) -> Result<LinkedModel, String> {
    let path = resolve_model_path(raw)?;
    let mut list = linked_at(dir);
    let model = match list.iter().find(|m| m.path == path) {
        Some(m) => m.clone(),
        None => {
            let name = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| "Model".into());
            let m = LinkedModel {
                id: format!("linked-{}", uuid::Uuid::new_v4().simple()),
                name,
                path,
            };
            list.push(m.clone());
            save_linked_at(dir, &list)?;
            m
        }
    };
    std::fs::write(dir.join("active"), &model.id).map_err(|e| e.to_string())?;
    Ok(model)
}

#[derive(serde::Deserialize)]
struct LinkBody {
    path: String,
}

async fn api_link(Json(b): Json<LinkBody>) -> Result<Json<Value>, (StatusCode, String)> {
    link_at(&models_dir(), &b.path).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    Ok(Json(catalog_json()))
}

/// Catalog in the shape the clients read.
pub fn catalog_json() -> Value {
    catalog_json_at(&models_dir())
}

pub fn catalog_json_at(dir: &std::path::Path) -> Value {
    let active = active_id_at(dir);
    let running = downloads().lock().clone();
    let failed = failed_downloads().lock().clone();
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
                "speed": model_info(e.id).speed,
                "qualityFr": model_info(e.id).quality_fr,
                "qualityEn": model_info(e.id).quality_en,
                "recommended": model_info(e.id).recommended,
                "failed": state == "available" && failed.contains(e.id),
            })
        })
        .collect();
    let mut models = models;
    for m in linked_at(dir) {
        let size = std::fs::metadata(&m.path).map(|x| x.len()).unwrap_or(0);
        models.push(json!({
            "id": m.id,
            "name": m.name,
            "size": size,
            "description": "",
            "language": null,
            "state": if m.path.exists() { "installed" } else { "missing" },
            "downloaded": null,
            "active": active.as_deref() == Some(m.id.as_str()) && m.path.exists(),
            "linkedFrom": m.path,
            "speed": "",
            "qualityFr": "",
            "qualityEn": "",
            "recommended": false,
        }));
    }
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
    failed_downloads().lock().remove(e.id);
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
            if err != "cancelled" {
                failed_downloads().lock().insert(e.id.to_string());
            }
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
    if let Some(len) = resp.content_length()
        && let Some(d) = downloads().lock().get_mut(e.id)
    {
        d.size = len;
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
    if let Some(m) = linked_at(&models_dir()).into_iter().find(|m| m.id == id) {
        if !m.path.exists() {
            return Err((StatusCode::CONFLICT, "Model file is missing".into()));
        }
        std::fs::write(models_dir().join("active"), &m.id)
            .map_err(|err| (StatusCode::INTERNAL_SERVER_ERROR, err.to_string()))?;
        return Ok(Json(catalog_json()));
    }
    let e = entry(&id).ok_or((StatusCode::NOT_FOUND, "Unknown model".into()))?;
    if !installed_path(e).exists() {
        return Err((StatusCode::CONFLICT, "Model not installed".into()));
    }
    std::fs::write(models_dir().join("active"), e.id)
        .map_err(|err| (StatusCode::INTERNAL_SERVER_ERROR, err.to_string()))?;
    Ok(Json(catalog_json()))
}

/// Installed model used for dictation: the selected one, else the first installed (catalog order).
/// Returns (id, name, path).
pub fn active_model() -> Option<(String, String, PathBuf)> {
    let dir = models_dir();
    let active = active_id_at(&dir);
    if let Some(m) = active
        .as_deref()
        .and_then(|id| linked_at(&dir).into_iter().find(|m| m.id == id))
        .filter(|m| m.path.exists())
    {
        return Some((m.id, m.name, m.path));
    }
    let installed = |e: &&CatalogEntry| dir.join(e.file).exists();
    let pick = active
        .as_deref()
        .and_then(|id| catalog().iter().filter(installed).find(|e| e.id == id))
        .or_else(|| catalog().iter().find(installed))?;
    Some((
        pick.id.to_string(),
        pick.name.to_string(),
        dir.join(pick.file),
    ))
}

async fn api_remove(AxPath(id): AxPath<String>) -> Result<Json<Value>, (StatusCode, String)> {
    let dir = models_dir();
    let mut list = linked_at(&dir);
    if let Some(i) = list.iter().position(|m| m.id == id) {
        // "Stop using your <name> file; the file stays on disk".
        list.remove(i);
        save_linked_at(&dir, &list).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
        if active_id().as_deref() == Some(id.as_str()) {
            let _ = std::fs::remove_file(dir.join("active"));
        }
        return Ok(Json(catalog_json()));
    }
    let e = entry(&id).ok_or((StatusCode::NOT_FOUND, "Unknown model".into()))?;
    if downloads().lock().contains_key(e.id) {
        return Err((StatusCode::CONFLICT, "Download running".into()));
    }
    let path = installed_path(e);
    if path.exists() {
        std::fs::remove_file(&path)
            .map_err(|err| (StatusCode::INTERNAL_SERVER_ERROR, err.to_string()))?;
    }
    if active_id().as_deref() == Some(e.id) {
        let _ = std::fs::remove_file(models_dir().join("active"));
    }
    Ok(Json(catalog_json()))
}

pub fn speech_models_router() -> Router {
    Router::new()
        .route("/api/speech/models", get(api_list))
        .route("/api/speech/models/link", post(api_link))
        .route("/api/speech/models/{id}", axum::routing::delete(api_remove))
        .route("/api/speech/models/{id}/install", post(api_install))
        .route("/api/speech/models/{id}/cancel", post(api_cancel))
        .route("/api/speech/models/{id}/select", post(api_select))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn links_a_model_file_or_folder_and_rejects_others() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("models");
        let src = dir.path().join("mine");
        std::fs::create_dir_all(&src).unwrap();
        std::fs::write(src.join("notes.txt"), b"hello").unwrap();
        assert!(link_at(&store, src.to_str().unwrap()).is_err());
        assert!(link_at(&store, src.join("notes.txt").to_str().unwrap()).is_err());
        assert!(link_at(&store, "relative/path").is_err());
        let mut body = b"lmgg".to_vec();
        body.extend_from_slice(&[0u8; 64]);
        std::fs::write(src.join("ggml-custom.bin"), &body).unwrap();
        let m = link_at(&store, src.to_str().unwrap()).unwrap();
        assert_eq!(m.name, "ggml-custom.bin");
        assert_eq!(active_id_at(&store).as_deref(), Some(m.id.as_str()));
        // Same file again: same id, one entry.
        let again = link_at(&store, src.join("ggml-custom.bin").to_str().unwrap()).unwrap();
        assert_eq!(again.id, m.id);
        assert_eq!(linked_at(&store).len(), 1);
        let cat = catalog_json_at(&store);
        let row = cat["models"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["id"] == m.id.as_str())
            .unwrap()
            .clone();
        assert_eq!(row["state"], "installed");
        assert_eq!(row["active"], true);
        assert!(
            row["linkedFrom"]
                .as_str()
                .unwrap()
                .ends_with("ggml-custom.bin")
        );
    }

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
