//! Page Workflows (Labs) : définitions en fichiers, runs, questions en attente.
//!
//! Moteur sur le modèle (`_chat.workflows`, `client-runtime/workflows.ts`) :
//! - une définition est un fichier JSON du dossier `workflows_dir()` :
//!   `{ "name": "...", "steps": [ ... ] }`, chaque étape a un `kind` :
//!   - `note` : une ligne de journal, finie tout de suite ;
//!   - `step` : un travail qui dure `seconds` et rend `text` ;
//!   - `wait` : une pause de `seconds` ;
//!   - `question` : une question à une personne (choix, raison exigée par choix) ;
//!   - `agent` : un tour d'agent dans un nouveau fil (`provider`, `prompt`) ; le fil reste ouvrable
//!     ("Watch live" / "Transcript") et sa dernière réponse devient le résumé de l'étape ;
//!   - `run` : lance un autre workflow (`file`) comme run enfant ("Open run") ;
//!   - `parallel` : des sous-étapes qui tournent en même temps (`steps`), avec `limit` (places
//!     libres, les autres attendent "queued, N ahead") et `first_wins` (la première branche finie
//!     retire les questions encore ouvertes des autres : "withdrawn by <branche>").
//! - chaque étape exécutée laisse un "beat" (nom, sorte, état, début, fin, résultat), lu par les
//!   apps comme le fil d'étapes (`WorkflowTimeline`, `WorkflowStepCard`).
//! - une question ouverte met le run en attente ("Needs you") ; réponse (choix, raison, qui), saut,
//!   retrait (`withdraw`, par qui et pourquoi), Stop, Resume, Cancel run (arrête aussi les agents).
//! - reprise automatique : une étape en échec met le run en pause
//!   (`failed`, compteur `pauses` + 1) ; la n-ième pause d'affilée reprend toute seule après
//!   `resume_after[n-1]` (par défaut 5, 20 puis 80 minutes), au-delà le run attend une personne.
//!   Une étape finie remet `pauses` à zéro. Stop (sur un run en pause) et Cancel run coupent la
//!   reprise automatique ; Resume reprend tout de suite. `resumes_at_ms` dit quand, sinon `null`.
//!
//! Aucune étape ne lance de commande : seule l'étape `agent` passe par le runtime (un tour normal,
//! avec le fournisseur nommé, soumis aux mêmes réglages que les autres tours).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post, put};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::now_ms;

type ApiError = (StatusCode, String);

/// Un choix : un texte, ou `{ "value", "description", "needs_reason" }`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum WfChoiceDef {
    Plain(String),
    Full {
        value: String,
        #[serde(default)]
        description: Option<String>,
        #[serde(default)]
        needs_reason: bool,
    },
}

impl WfChoiceDef {
    pub fn value(&self) -> &str {
        match self {
            Self::Plain(v) => v,
            Self::Full { value, .. } => value,
        }
    }
    fn info(&self) -> WfChoice {
        match self {
            Self::Plain(v) => WfChoice {
                value: v.clone(),
                description: None,
                needs_reason: false,
            },
            Self::Full {
                value,
                description,
                needs_reason,
            } => WfChoice {
                value: value.clone(),
                description: description.clone().filter(|d| !d.trim().is_empty()),
                needs_reason: *needs_reason,
            },
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WfChoice {
    pub value: String,
    pub description: Option<String>,
    pub needs_reason: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct WfStep {
    pub kind: String,
    /// Nom affiché du beat ; à défaut, dérivé du texte ou de la sorte.
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub seconds: u64,
    #[serde(default)]
    pub kind_of_question: String,
    #[serde(default)]
    pub choices: Vec<WfChoiceDef>,
    /// Étape `agent` : fournisseur (par défaut `replay`) et consigne.
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub prompt: String,
    /// Étape `question` : nom de l'étape `agent` qui la pose ("Ask the agent first").
    #[serde(default)]
    pub from_agent: String,
    /// Étape `run` : fichier du workflow enfant.
    #[serde(default)]
    pub file: String,
    /// Étape `parallel`.
    #[serde(default)]
    pub steps: Vec<WfStep>,
    #[serde(default)]
    pub limit: usize,
    #[serde(default)]
    pub first_wins: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WfDefinition {
    pub name: String,
    #[serde(default)]
    pub steps: Vec<WfStep>,
    /// Délais de reprise automatique après la 1re, 2e,... pause d'affilée,
    /// en mots : "5 minutes", "30 seconds", "2 hours". Absent : 5, 20 puis 80 minutes. `[]` : jamais.
    #[serde(
        default,
        alias = "resumeAfter",
        skip_serializing_if = "Option::is_none"
    )]
    pub resume_after: Option<Vec<String>>,
}

/// `[`5 minutes`, `20 minutes`, `80 minutes`]` quand la définition n'en donne pas.
pub const DEFAULT_RESUME_AFTER: [&str; 3] = ["5 minutes", "20 minutes", "80 minutes"];

/// Une durée en mots ("5 minutes", "1 hour", "30 s", "500 ms") en millisecondes.
pub fn duration_ms(text: &str) -> Option<i64> {
    let t = text.trim().to_ascii_lowercase();
    let split = t.find(|c: char| !(c.is_ascii_digit() || c == '.'))?;
    let (num, unit) = t.split_at(split);
    let n: f64 = num.parse().ok()?;
    let per = match unit.trim() {
        "ms" | "millis" | "millisecond" | "milliseconds" => 1.0,
        "s" | "sec" | "secs" | "second" | "seconds" => 1_000.0,
        "m" | "min" | "mins" | "minute" | "minutes" => 60_000.0,
        "h" | "hr" | "hrs" | "hour" | "hours" => 3_600_000.0,
        "d" | "day" | "days" => 86_400_000.0,
        _ => return None,
    };
    let ms = n * per;
    (ms.is_finite() && ms >= 0.0).then_some(ms.round() as i64)
}

impl WfDefinition {
    /// Délais de reprise en millisecondes (déjà vérifiés par `parse_definition`).
    pub fn resume_after_ms(&self) -> Vec<i64> {
        match &self.resume_after {
            Some(v) => v.iter().filter_map(|d| duration_ms(d)).collect(),
            None => DEFAULT_RESUME_AFTER
                .iter()
                .filter_map(|d| duration_ms(d))
                .collect(),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct WfFile {
    pub file: String,
    pub path: String,
    pub content: String,
    pub modified_ms: i64,
    /// `None` si le fichier se charge ; sinon "Does not load" et la raison.
    pub error: Option<String>,
    pub workflows: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WfEvent {
    pub at_ms: i64,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WfQuestion {
    /// Index de l'étape de premier niveau (compatibilité Mac : `step == run.step`).
    pub step: usize,
    /// Nom du beat qui pose la question (clé pour répondre quand plusieurs sont ouvertes).
    #[serde(default)]
    pub beat: String,
    pub title: String,
    #[serde(default)]
    pub body: Option<String>,
    pub kind: String,
    pub choices: Vec<String>,
    #[serde(default)]
    pub choice_info: Vec<WfChoice>,
    #[serde(default)]
    pub asked_ms: i64,
    pub answer: Option<String>,
    pub reason: Option<String>,
    #[serde(default)]
    pub answered_by: Option<String>,
    #[serde(default)]
    pub answered_session: Option<String>,
    #[serde(default)]
    pub answered_ms: Option<i64>,
    #[serde(default)]
    pub withdrawn_by: Option<String>,
    #[serde(default)]
    pub withdrawn_reason: Option<String>,
    pub skipped: bool,
    /// Fil de l'agent qui pose la question, s'il y en a un.
    #[serde(default)]
    pub thread_id: Option<String>,
}

impl WfQuestion {
    pub fn is_open(&self) -> bool {
        self.answer.is_none() && !self.skipped && self.withdrawn_by.is_none()
    }
}

/// Une étape exécutée.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct WfBeat {
    pub name: String,
    /// note | step | sleep | ask | agent | run
    pub kind: String,
    /// queued | running | done | failed
    pub status: String,
    pub start_ms: i64,
    pub end_ms: i64,
    /// Index de l'étape de premier niveau ; les branches d'un `parallel` partagent le même.
    pub step: usize,
    pub parallel: bool,
    /// File d'attente d'un `parallel` limité : nombre de branches devant celle-ci.
    #[serde(default)]
    pub ahead: Option<usize>,
    #[serde(default)]
    pub detail: Option<String>,
    /// `step` / `note` : la ligne de résultat ; `agent` : ce que l'agent a dit.
    #[serde(default)]
    pub said: Option<String>,
    #[serde(default)]
    pub thread_id: Option<String>,
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub child_run: Option<String>,
    #[serde(default)]
    pub child_title: Option<String>,
    /// Échéance d'un `wait` / `step` (ms).
    #[serde(default)]
    pub due_ms: i64,
    /// Combien de fois l'étape a été tentée.
    #[serde(default)]
    pub attempts: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct WfSubject {
    /// issue | pull_request
    pub kind: String,
    pub number: u64,
    #[serde(default)]
    pub title: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WfRun {
    pub id: String,
    pub workflow: String,
    pub file: String,
    /// running | waiting | stopped | cancelled | completed | failed
    pub status: String,
    pub step: usize,
    pub started_ms: i64,
    pub updated_ms: i64,
    pub transcript: Vec<WfEvent>,
    pub questions: Vec<WfQuestion>,
    #[serde(default)]
    pub beats: Vec<WfBeat>,
    /// Raison de la pause ou de l'échec ("A step failed." par défaut côté apps).
    #[serde(default)]
    pub detail: Option<String>,
    /// Vrai quand la définition ne se charge plus : le run ne peut pas reprendre.
    #[serde(default)]
    pub unregistered: bool,
    #[serde(default)]
    pub parent_run: Option<String>,
    #[serde(default)]
    pub subject: Option<WfSubject>,
    /// Pauses d'affilée dues à une étape en échec.
    #[serde(default)]
    pub pauses: u32,
    /// Quand un run en pause reprend tout seul ; `None` quand il attend une personne.
    #[serde(default)]
    pub resumes_at_ms: Option<i64>,
    #[serde(skip)]
    pub steps: Vec<WfStep>,
    /// Délais de reprise de la définition, en ms.
    #[serde(skip)]
    pub resume_after_ms: Vec<i64>,
    /// Tentatives déjà faites par beat, gardées quand un beat raté est relancé.
    #[serde(skip)]
    pub tries: HashMap<String, u32>,
    /// Génération du pilote : un pilote plus ancien s'arrête quand un autre prend le run.
    #[serde(skip)]
    pub driver: u64,
}

/// Fait tourner l'étape `agent` : un fil, un tour, puis l'état du tour.
pub trait WfAgentHost: Send + Sync {
    /// Crée un fil, envoie la consigne ; renvoie l'id du fil et celui du tour.
    fn start(&self, title: &str, provider: &str, prompt: &str) -> Result<(String, String), String>;
    fn poll(&self, thread_id: &str, run_id: &str) -> AgentPoll;
    fn cancel(&self, thread_id: &str);
}

#[derive(Debug, Clone, PartialEq)]
pub enum AgentPoll {
    Running,
    Done(Option<String>),
    Failed(String),
}

#[derive(Clone)]
pub struct LabsState {
    dir: PathBuf,
    runs: Arc<Mutex<Vec<WfRun>>>,
    host: Option<Arc<dyn WfAgentHost>>,
    /// Id du tour de chaque fil d'agent (thread_id -> run_id), hors sérialisation.
    agent_runs: Arc<Mutex<HashMap<String, String>>>,
}

/// Dossier des définitions : `FONDATION_WORKFLOWS_DIR`, sinon `~/.fondation/userdata/workflows`,
/// et sous Windows `workflows` dans le dossier de données du démon (`data_dir`).
pub fn workflows_dir(data_dir: &Path) -> PathBuf {
    std::env::var_os("FONDATION_WORKFLOWS_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| default_workflows_dir(data_dir))
}

fn default_workflows_dir(data_dir: &Path) -> PathBuf {
    if cfg!(windows) {
        return data_dir.join("workflows");
    }
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".fondation/userdata/workflows")
}

pub fn workflows_labs_router(data_dir: &Path, host: Option<Arc<dyn WfAgentHost>>) -> Router {
    let dir = workflows_dir(data_dir);
    let _ = std::fs::create_dir_all(&dir);
    Router::new()
        .route("/api/labs/workflows/definitions", get(list_definitions))
        .route(
            "/api/labs/workflows/definitions/{file}",
            put(save_definition).delete(delete_definition),
        )
        .route("/api/labs/workflows/runs", get(list_runs).post(start_run))
        .route("/api/labs/workflows/runs/{id}/{action}", post(run_action))
        .with_state(LabsState {
            dir,
            runs: Arc::new(Mutex::new(Vec::new())),
            host,
            agent_runs: Arc::new(Mutex::new(HashMap::new())),
        })
}

fn bad<E: std::fmt::Display>(e: E) -> ApiError {
    (StatusCode::BAD_REQUEST, e.to_string())
}

/// Nom de fichier sûr : pas de chemin, extension `.json`.
pub fn safe_file(name: &str) -> Result<String, ApiError> {
    let n = name.trim();
    if n.is_empty() || n.contains('/') || n.contains('\\') || n.starts_with('.') {
        return Err(bad("File name must be a plain name such as nightly.json"));
    }
    Ok(if n.ends_with(".json") {
        n.to_string()
    } else {
        format!("{n}.json")
    })
}

fn check_step(s: &WfStep, at: &str, nested: bool) -> Result<(), String> {
    match s.kind.as_str() {
        "note" | "wait" | "step" | "until" => Ok(()),
        "question" if !s.choices.is_empty() => Ok(()),
        "question" => Err(format!("step {at}: a question needs choices")),
        "agent" if !s.prompt.trim().is_empty() => Ok(()),
        "agent" => Err(format!("step {at}: an agent step needs a prompt")),
        "run" if !s.file.trim().is_empty() => safe_file(&s.file).map(|_| ()).map_err(|e| e.1),
        "run" => Err(format!("step {at}: a run step needs a file")),
        "parallel" if nested => Err(format!("step {at}: parallel steps cannot nest")),
        "parallel" if s.steps.len() < 2 => {
            Err(format!("step {at}: parallel needs two steps or more"))
        }
        "parallel" => {
            for (j, sub) in s.steps.iter().enumerate() {
                check_step(sub, &format!("{at}.{}", j + 1), true)?;
            }
            Ok(())
        }
        k => Err(format!("step {at}: unknown kind {k:?}")),
    }
}

pub fn parse_definition(content: &str) -> Result<WfDefinition, String> {
    let d: WfDefinition = serde_json::from_str(content).map_err(|e| e.to_string())?;
    if d.name.trim().is_empty() {
        return Err("Defines no workflows".into());
    }
    for (i, s) in d.steps.iter().enumerate() {
        check_step(s, &(i + 1).to_string(), false)?;
    }
    for t in d.resume_after.iter().flatten() {
        if duration_ms(t).is_none() {
            return Err(format!(
                "workflow(\"{}\")'s resumeAfter takes durations such as \"5 minutes\": {t:?} is not one",
                d.name
            ));
        }
    }
    Ok(d)
}

fn read_files(dir: &Path) -> Vec<WfFile> {
    let mut out = Vec::new();
    if let Ok(rd) = std::fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            if p.extension().and_then(|x| x.to_str()) != Some("json") {
                continue;
            }
            let content = std::fs::read_to_string(&p).unwrap_or_default();
            let modified_ms = e
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            let (error, workflows) = match parse_definition(&content) {
                Ok(d) => (None, vec![d.name]),
                Err(e) => (Some(e), vec![]),
            };
            out.push(WfFile {
                file: e.file_name().to_string_lossy().to_string(),
                path: p.display().to_string(),
                content,
                modified_ms,
                error,
                workflows,
            });
        }
    }
    out.sort_by(|a, b| a.file.cmp(&b.file));
    out
}

async fn list_definitions(State(s): State<LabsState>) -> Json<Value> {
    Json(serde_json::json!({ "dir": s.dir.display().to_string(), "files": read_files(&s.dir) }))
}

#[derive(Deserialize)]
struct SaveBody {
    content: String,
}

async fn save_definition(
    State(s): State<LabsState>,
    AxumPath(file): AxumPath<String>,
    Json(b): Json<SaveBody>,
) -> Result<Json<Value>, ApiError> {
    let f = safe_file(&file)?;
    std::fs::write(s.dir.join(&f), &b.content).map_err(bad)?;
    let loads = parse_definition(&b.content);
    Ok(Json(serde_json::json!({
        "file": f,
        "status": if loads.is_ok() { "Saved and running" } else { "Saved, but it does not run yet." },
        "error": loads.err(),
    })))
}

async fn delete_definition(
    State(s): State<LabsState>,
    AxumPath(file): AxumPath<String>,
) -> Result<StatusCode, ApiError> {
    let f = safe_file(&file)?;
    std::fs::remove_file(s.dir.join(f)).map_err(bad)?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize, Default)]
struct RunsQuery {
    /// `issue:58` ou `pull_request:12` : les runs dont c'est le sujet.
    #[serde(default)]
    subject: Option<String>,
}

async fn list_runs(State(s): State<LabsState>, Query(q): Query<RunsQuery>) -> Json<Vec<WfRun>> {
    let mut v = s
        .runs
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    // Un run arrêté ou en échec ne reprend que si sa définition se charge encore.
    for r in v
        .iter_mut()
        .filter(|r| r.status == "stopped" || r.status == "failed")
    {
        r.unregistered = std::fs::read_to_string(s.dir.join(&r.file))
            .ok()
            .and_then(|c| parse_definition(&c).ok())
            .is_none();
    }
    if let Some(sub) = q.subject.as_deref() {
        v.retain(|r| {
            r.subject
                .as_ref()
                .is_some_and(|x| format!("{}:{}", x.kind, x.number) == sub)
        });
    }
    v.sort_by_key(|a| std::cmp::Reverse(a.started_ms));
    Json(v)
}

#[derive(Deserialize)]
struct StartBody {
    file: String,
    #[serde(default)]
    subject: Option<WfSubject>,
}

fn new_run(
    dir: &Path,
    file: &str,
    parent: Option<String>,
    subject: Option<WfSubject>,
) -> Result<WfRun, ApiError> {
    let f = safe_file(file)?;
    let content = std::fs::read_to_string(dir.join(&f)).map_err(bad)?;
    let def = parse_definition(&content).map_err(bad)?;
    let now = now_ms();
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let seq = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    Ok(WfRun {
        id: format!("run_{:x}{:02x}", now, seq % 256),
        workflow: def.name.clone(),
        file: f,
        status: "running".into(),
        step: 0,
        started_ms: now,
        updated_ms: now,
        transcript: vec![WfEvent {
            at_ms: now,
            text: format!("Started {}", def.name),
        }],
        questions: vec![],
        beats: vec![],
        detail: None,
        unregistered: false,
        parent_run: parent,
        subject,
        pauses: 0,
        resumes_at_ms: None,
        resume_after_ms: def.resume_after_ms(),
        steps: def.steps,
        tries: HashMap::new(),
        driver: 0,
    })
}

async fn start_run(
    State(s): State<LabsState>,
    Json(b): Json<StartBody>,
) -> Result<Json<WfRun>, ApiError> {
    let run = new_run(&s.dir, &b.file, None, b.subject.filter(|x| x.number > 0))?;
    s.runs
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .push(run.clone());
    spawn_driver(s.clone(), run.id.clone());
    Ok(Json(run))
}

/// Ce qu'un tour de moteur demande au pilote, hors du verrou des runs.
#[derive(Debug, Default, PartialEq)]
pub struct TickOut {
    /// Runs enfants à lancer : (nom du beat, fichier).
    pub children: Vec<(String, String)>,
}

/// Fait avancer un run tant qu'il est "running" ou "waiting" (une question n'arrête pas les
/// branches parallèles).
fn spawn_driver(s: LabsState, id: String) {
    let generation = {
        let mut g = s.runs.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(r) = g.iter_mut().find(|r| r.id == id) else {
            return;
        };
        r.driver += 1;
        r.driver
    };
    tokio::spawn(async move {
        loop {
            let out: Option<TickOut> = {
                let mut g = s.runs.lock().unwrap_or_else(PoisonError::into_inner);
                let Some(r) = g.iter_mut().find(|r| r.id == id) else {
                    return;
                };
                if r.driver != generation {
                    return;
                }
                if r.status == "failed" && r.resumes_at_ms.is_some() {
                    // En pause : le pilote attend l'heure de reprise.
                    let now = now_ms();
                    if retry_due(r, now) {
                        let loads = std::fs::read_to_string(s.dir.join(&r.file))
                            .ok()
                            .and_then(|c| parse_definition(&c).ok());
                        r.unregistered = loads.is_none();
                        if let Some(def) = loads {
                            r.resume_after_ms = def.resume_after_ms();
                            resume_failed(r, now, true);
                        }
                    }
                    None
                } else {
                    if r.status != "running" && r.status != "waiting" {
                        return;
                    }
                    let mut agents = s.agent_runs.lock().unwrap_or_else(PoisonError::into_inner);
                    Some(tick(r, s.host.as_deref(), &mut agents, now_ms()))
                }
            };
            let Some(out) = out else {
                tokio::time::sleep(Duration::from_millis(500)).await;
                continue;
            };
            for (beat, file) in out.children {
                let child = match new_run(&s.dir, &file, Some(id.clone()), None) {
                    Ok(c) => c,
                    Err(e) => {
                        let mut g = s.runs.lock().unwrap_or_else(PoisonError::into_inner);
                        if let Some(r) = g.iter_mut().find(|r| r.id == id) {
                            fail_beat(r, &beat, &e.1, now_ms());
                        }
                        continue;
                    }
                };
                let cid = child.id.clone();
                let title = child.workflow.clone();
                {
                    let mut g = s.runs.lock().unwrap_or_else(PoisonError::into_inner);
                    g.push(child);
                    if let Some(r) = g.iter_mut().find(|r| r.id == id)
                        && let Some(b) = r.beats.iter_mut().rev().find(|b| b.name == beat)
                    {
                        b.child_run = Some(cid.clone());
                        b.child_title = Some(title);
                    }
                }
                spawn_driver(s.clone(), cid);
            }
            // État des runs enfants : un beat `run` finit avec son enfant.
            {
                let mut g = s.runs.lock().unwrap_or_else(PoisonError::into_inner);
                let states: HashMap<String, (String, Option<String>)> = g
                    .iter()
                    .map(|r| (r.id.clone(), (r.status.clone(), r.detail.clone())))
                    .collect();
                if let Some(r) = g.iter_mut().find(|r| r.id == id) {
                    settle_children(r, &states, now_ms());
                }
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
    });
}

fn beat_name(s: &WfStep, i: usize) -> String {
    if !s.name.trim().is_empty() {
        return s.name.trim().to_string();
    }
    match s.kind.as_str() {
        "note" | "step" if !s.text.is_empty() => s.text.clone(),
        "question" if !s.title.is_empty() => s.title.clone(),
        "wait" => format!("Wait {} s", s.seconds),
        "until" if !s.text.is_empty() => s.text.clone(),
        "until" => format!("Signal {}", i + 1),
        "agent" => format!("Agent {}", i + 1),
        "run" => s.file.trim_end_matches(".json").to_string(),
        k => format!("{k} {}", i + 1),
    }
}

fn open_beat(
    r: &mut WfRun,
    s: &WfStep,
    name: String,
    parallel: bool,
    now: i64,
    queued: Option<usize>,
) {
    let kind = match s.kind.as_str() {
        "wait" => "sleep",
        "until" => "wait",
        "question" => "ask",
        k => k,
    }
    .to_string();
    r.beats.push(WfBeat {
        kind,
        status: if queued.is_some() {
            "queued".into()
        } else {
            "running".into()
        },
        start_ms: now,
        end_ms: now,
        step: r.step,
        parallel,
        ahead: queued,
        provider: (s.kind == "agent").then(|| {
            if s.provider.is_empty() {
                "replay".into()
            } else {
                s.provider.clone()
            }
        }),
        attempts: r.tries.get(&name).copied().unwrap_or(0) + 1,
        name,
        ..Default::default()
    });
}

/// Met le run en pause après une étape en échec et calcule sa reprise.
pub fn pause_failed(r: &mut WfRun, now: i64) {
    r.status = "failed".into();
    r.pauses += 1;
    r.updated_ms = now;
    r.resumes_at_ms = r
        .resume_after_ms
        .get(r.pauses as usize - 1)
        .map(|d| now + d);
}

/// Vrai quand un run en pause doit reprendre tout seul maintenant.
pub fn retry_due(r: &WfRun, now: i64) -> bool {
    r.status == "failed" && !r.unregistered && r.resumes_at_ms.is_some_and(|t| t <= now)
}

/// Reprend un run en pause : seuls les beats ratés de l'étape courante repartent ; ce qui a fini
/// avant est gardé. `by_itself` : reprise automatique.
pub fn resume_failed(r: &mut WfRun, now: i64, by_itself: bool) {
    let step = r.step;
    for b in r
        .beats
        .iter()
        .filter(|x| x.step == step && x.status == "failed")
    {
        r.tries.insert(b.name.clone(), b.attempts.max(1));
    }
    r.beats
        .retain(|x| !(x.step == step && x.status == "failed"));
    r.status = "running".into();
    r.detail = None;
    r.resumes_at_ms = None;
    r.updated_ms = now;
    r.transcript.push(WfEvent {
        at_ms: now,
        text: if by_itself {
            "Tried again by itself".into()
        } else {
            "Resumed".into()
        },
    });
}

fn fail_beat(r: &mut WfRun, name: &str, why: &str, now: i64) {
    if let Some(b) = r
        .beats
        .iter_mut()
        .rev()
        .find(|b| b.name == name && b.status != "done")
    {
        b.status = "failed".into();
        b.detail = Some(why.to_string());
        b.end_ms = now;
    }
    r.transcript.push(WfEvent {
        at_ms: now,
        text: format!("{name} failed: {why}"),
    });
}

fn settle_children(r: &mut WfRun, states: &HashMap<String, (String, Option<String>)>, now: i64) {
    for b in r
        .beats
        .iter_mut()
        .filter(|b| b.kind == "run" && b.status == "running")
    {
        let Some(cid) = &b.child_run else { continue };
        match states.get(cid).map(|(s, d)| (s.as_str(), d.clone())) {
            Some(("completed", _)) => {
                b.status = "done".into();
                b.end_ms = now;
            }
            Some(("failed", d)) | Some(("cancelled", d)) => {
                b.status = "failed".into();
                b.detail = Some(d.unwrap_or_else(|| "The child run ended".into()));
                b.end_ms = now;
            }
            _ => {}
        }
    }
}

/// Fait avancer le beat `b_idx` d'une étape `s` (hors parallèle). Renvoie vrai quand il est fini.
fn drive_beat(
    r: &mut WfRun,
    b_idx: usize,
    s: &WfStep,
    host: Option<&dyn WfAgentHost>,
    agents: &mut HashMap<String, String>,
    out: &mut TickOut,
    now: i64,
) -> bool {
    let step_idx = r.step;
    let name = r.beats[b_idx].name.clone();
    if r.beats[b_idx].status == "queued" {
        return false;
    }
    if r.beats[b_idx].status != "running" {
        return true;
    }
    match s.kind.as_str() {
        "note" => {
            let b = &mut r.beats[b_idx];
            b.status = "done".into();
            b.said = Some(s.text.clone()).filter(|t| !t.is_empty());
            b.end_ms = now;
            r.transcript.push(WfEvent {
                at_ms: now,
                text: s.text.clone(),
            });
            true
        }
        "wait" | "step" => {
            let b = &mut r.beats[b_idx];
            if b.due_ms == 0 {
                b.due_ms = now + (s.seconds as i64) * 1000;
            }
            if now < b.due_ms {
                return false;
            }
            b.status = "done".into();
            b.end_ms = now;
            if s.kind == "wait" {
                r.transcript.push(WfEvent {
                    at_ms: now,
                    text: format!("Waited {} s", s.seconds),
                });
            } else {
                b.said = Some(s.text.clone()).filter(|t| !t.is_empty());
                r.transcript.push(WfEvent {
                    at_ms: now,
                    text: s.text.clone(),
                });
            }
            true
        }
        // "wait" : attend un signal extérieur (POST.../signal), sans délai.
        "until" => false,
        "question" => {
            if !r
                .questions
                .iter()
                .any(|q| q.beat == name && q.step == step_idx)
            {
                let thread = (!s.from_agent.is_empty())
                    .then(|| {
                        r.beats
                            .iter()
                            .rev()
                            .find(|b| b.name == s.from_agent)
                            .and_then(|b| b.thread_id.clone())
                    })
                    .flatten();
                r.questions.push(WfQuestion {
                    step: step_idx,
                    beat: name.clone(),
                    title: if s.title.is_empty() {
                        s.text.clone()
                    } else {
                        s.title.clone()
                    },
                    body: Some(s.body.clone()).filter(|b| !b.trim().is_empty()),
                    kind: if s.kind_of_question.is_empty() {
                        "Other".into()
                    } else {
                        s.kind_of_question.clone()
                    },
                    choices: s.choices.iter().map(|c| c.value().to_string()).collect(),
                    choice_info: s.choices.iter().map(WfChoiceDef::info).collect(),
                    asked_ms: now,
                    answer: None,
                    reason: None,
                    answered_by: None,
                    answered_session: None,
                    answered_ms: None,
                    withdrawn_by: None,
                    withdrawn_reason: None,
                    skipped: false,
                    thread_id: thread,
                });
                r.transcript.push(WfEvent {
                    at_ms: now,
                    text: "Waiting on you".into(),
                });
            }
            let q = r
                .questions
                .iter()
                .find(|q| q.beat == name && q.step == step_idx)
                .unwrap();
            if q.is_open() {
                return false;
            }
            let b = &mut r.beats[b_idx];
            b.status = "done".into();
            b.end_ms = q.answered_ms.unwrap_or(now);
            true
        }
        "agent" => {
            let Some(host) = host else {
                fail_beat(r, &name, "No agent runtime on this server", now);
                return true;
            };
            let thread = r.beats[b_idx].thread_id.clone();
            match thread {
                None => match host.start(
                    &format!("{} · {}", r.workflow, name),
                    r.beats[b_idx].provider.as_deref().unwrap_or("replay"),
                    &s.prompt,
                ) {
                    Ok((tid, run_id)) => {
                        agents.insert(tid.clone(), run_id);
                        r.beats[b_idx].thread_id = Some(tid);
                        r.transcript.push(WfEvent {
                            at_ms: now,
                            text: format!("{name} started"),
                        });
                        false
                    }
                    Err(e) => {
                        fail_beat(r, &name, &e, now);
                        true
                    }
                },
                Some(tid) => {
                    let run_id = agents.get(&tid).cloned().unwrap_or_default();
                    match host.poll(&tid, &run_id) {
                        AgentPoll::Running => false,
                        AgentPoll::Done(said) => {
                            let b = &mut r.beats[b_idx];
                            b.status = "done".into();
                            b.said = said.filter(|t| !t.trim().is_empty());
                            b.end_ms = now;
                            r.transcript.push(WfEvent {
                                at_ms: now,
                                text: format!("{name} finished"),
                            });
                            true
                        }
                        AgentPoll::Failed(why) => {
                            fail_beat(r, &name, &why, now);
                            true
                        }
                    }
                }
            }
        }
        "run" => {
            if r.beats[b_idx].child_run.is_none() && r.beats[b_idx].due_ms == 0 {
                r.beats[b_idx].due_ms = now;
                out.children.push((name, s.file.clone()));
            }
            false
        }
        _ => true,
    }
}

/// Un tour de moteur : avance l'étape de premier niveau courante.
pub fn tick(
    r: &mut WfRun,
    host: Option<&dyn WfAgentHost>,
    agents: &mut HashMap<String, String>,
    now: i64,
) -> TickOut {
    let mut out = TickOut::default();
    loop {
        r.updated_ms = now;
        let Some(step) = r.steps.get(r.step).cloned() else {
            r.status = "completed".into();
            r.pauses = 0;
            r.resumes_at_ms = None;
            r.transcript.push(WfEvent {
                at_ms: now,
                text: "Finished".into(),
            });
            return out;
        };
        let here: Vec<usize> = (0..r.beats.len())
            .filter(|&i| r.beats[i].step == r.step)
            .collect();
        let finished = if step.kind == "parallel" {
            if here.is_empty() {
                let limit = if step.limit == 0 {
                    usize::MAX
                } else {
                    step.limit
                };
                for (j, sub) in step.steps.iter().enumerate() {
                    let queued = (j >= limit).then(|| j - limit);
                    open_beat(r, sub, beat_name(sub, j), true, now, queued);
                }
                r.transcript.push(WfEvent {
                    at_ms: now,
                    text: format!("{} in parallel", step.steps.len()),
                });
            }
            let here: Vec<usize> = (0..r.beats.len())
                .filter(|&i| r.beats[i].step == r.step)
                .collect();
            let mut all = true;
            let mut first_done: Option<String> = None;
            for (j, &bi) in here.iter().enumerate() {
                let was_done = r.beats[bi].status == "done";
                let done = drive_beat(r, bi, &step.steps[j], host, agents, &mut out, now);
                if done && !was_done && r.beats[bi].status == "done" && first_done.is_none() {
                    first_done = Some(r.beats[bi].name.clone());
                }
                all &= done;
            }
            // Places libérées : la file avance.
            let limit = if step.limit == 0 {
                usize::MAX
            } else {
                step.limit
            };
            let busy = here
                .iter()
                .filter(|&&bi| r.beats[bi].status == "running")
                .count();
            let mut free = limit.saturating_sub(busy);
            let mut ahead = 0;
            for &bi in &here {
                if r.beats[bi].status == "queued" {
                    if free > 0 {
                        r.beats[bi].status = "running".into();
                        r.beats[bi].ahead = None;
                        r.beats[bi].start_ms = now;
                        free -= 1;
                        all = false;
                    } else {
                        r.beats[bi].ahead = Some(ahead);
                        ahead += 1;
                    }
                }
            }
            if step.first_wins
                && let Some(winner) = first_done
            {
                let open: Vec<String> = r
                    .questions
                    .iter()
                    .filter(|q| q.step == r.step && q.is_open() && q.beat != winner)
                    .map(|q| q.beat.clone())
                    .collect();
                for beat in open {
                    withdraw(
                        r,
                        Some(&beat),
                        &winner,
                        Some(format!("{winner} finished first")),
                        now,
                    );
                }
                all = here
                    .iter()
                    .all(|&bi| matches!(r.beats[bi].status.as_str(), "done" | "failed"));
            }
            all
        } else {
            let bi = match here.first() {
                Some(&bi) => bi,
                None => {
                    open_beat(r, &step, beat_name(&step, r.step), false, now, None);
                    r.beats.len() - 1
                }
            };
            drive_beat(r, bi, &step, host, agents, &mut out, now)
        };
        let here: Vec<usize> = (0..r.beats.len())
            .filter(|&i| r.beats[i].step == r.step)
            .collect();
        if let Some(&bi) = here.iter().find(|&&bi| r.beats[bi].status == "failed")
            && finished
        {
            r.detail = r.beats[bi].detail.clone();
            pause_failed(r, now);
            return out;
        }
        if !finished {
            let waits = r.questions.iter().any(|q| q.step == r.step && q.is_open());
            r.status = if waits {
                "waiting".into()
            } else {
                "running".into()
            };
            return out;
        }
        r.step += 1;
        r.status = "running".into();
        // Une étape finie remet le compteur de pauses à zéro.
        r.pauses = 0;
        // Les étapes instantanées s'enchaînent dans le même tour.
        if !matches!(r.steps.get(r.step).map(|s| s.kind.as_str()), Some("note")) {
            if r.step >= r.steps.len() {
                continue;
            }
            return out;
        }
    }
}

/// Retire une question ouverte ; `beat = None` : la première ouverte.
pub fn withdraw(
    r: &mut WfRun,
    beat: Option<&str>,
    by: &str,
    reason: Option<String>,
    now: i64,
) -> bool {
    let step = r.step;
    let Some(q) = r
        .questions
        .iter_mut()
        .find(|q| q.step == step && q.is_open() && beat.is_none_or(|b| q.beat == b))
    else {
        return false;
    };
    q.withdrawn_by = Some(by.to_string());
    q.withdrawn_reason = reason.filter(|s| !s.trim().is_empty());
    let name = q.beat.clone();
    if let Some(b) = r
        .beats
        .iter_mut()
        .rev()
        .find(|b| b.name == name && b.step == step)
    {
        b.status = "done".into();
        b.end_ms = now;
    }
    r.transcript.push(WfEvent {
        at_ms: now,
        text: format!("Withdrawn by {by}"),
    });
    true
}

#[derive(Deserialize, Default)]
struct ActionBody {
    #[serde(default)]
    choice: Option<String>,
    #[serde(default)]
    reason: Option<String>,
    /// Beat visé quand plusieurs questions sont ouvertes.
    #[serde(default)]
    step: Option<String>,
    /// Qui répond ou retire (nom du client, de l'outil ou de l'agent).
    #[serde(default)]
    by: Option<String>,
    /// Session du client qui répond ("You answered" côté apps).
    #[serde(default)]
    session: Option<String>,
}

async fn run_action(
    State(s): State<LabsState>,
    AxumPath((id, action)): AxumPath<(String, String)>,
    body: Option<Json<ActionBody>>,
) -> Result<Json<WfRun>, ApiError> {
    let b = body.map(|j| j.0).unwrap_or_default();
    let (out, restart, cancel_threads) = {
        let mut g = s.runs.lock().unwrap_or_else(PoisonError::into_inner);
        let r = g
            .iter_mut()
            .find(|r| r.id == id)
            .ok_or((StatusCode::NOT_FOUND, "This run is not here".to_string()))?;
        if action == "resume" {
            // La définition doit encore se charger.
            let loads = std::fs::read_to_string(s.dir.join(&r.file))
                .ok()
                .and_then(|c| parse_definition(&c).ok());
            r.unregistered = loads.is_none();
            if r.unregistered {
                return Err(bad(
                    "It cannot go on until its workflow version is registered again.",
                ));
            }
        }
        let threads: Vec<String> = if action == "cancel" || action == "stop" {
            r.beats
                .iter()
                .filter(|b| b.kind == "agent" && b.status == "running")
                .filter_map(|b| b.thread_id.clone())
                .collect()
        } else {
            vec![]
        };
        let restart = apply_action(r, &action, b).map_err(bad)?;
        (r.clone(), restart, threads)
    };
    if let Some(host) = &s.host {
        for t in cancel_threads {
            host.cancel(&t);
        }
    }
    if restart {
        spawn_driver(s.clone(), id);
    }
    Ok(Json(out))
}

/// Cancel run / Stop / Resume / answer / skip / withdraw. Renvoie vrai si le run doit repartir.
fn apply_action(r: &mut WfRun, action: &str, b: ActionBody) -> Result<bool, String> {
    let now = now_ms();
    let done = matches!(r.status.as_str(), "cancelled" | "completed");
    match action {
        "cancel" if !done => {
            r.status = "cancelled".into();
            r.pauses = 0;
            r.resumes_at_ms = None;
            for beat in r
                .beats
                .iter_mut()
                .filter(|x| x.status == "running" || x.status == "queued")
            {
                beat.status = "failed".into();
                beat.detail = Some("Cancelled".into());
                beat.end_ms = now;
            }
            r.transcript.push(WfEvent {
                at_ms: now,
                text: "Cancelled".into(),
            });
            Ok(false)
        }
        "stop" if r.status == "running" || r.status == "waiting" || r.status == "failed" => {
            // Sur un run en pause, Stop coupe la reprise automatique ; Resume reste possible.
            r.status = "stopped".into();
            r.resumes_at_ms = None;
            r.detail = Some("The run was stopped.".into());
            r.transcript.push(WfEvent {
                at_ms: now,
                text: "Stopped".into(),
            });
            Ok(false)
        }
        "resume" if r.status == "stopped" || r.status == "failed" => {
            // Un échec reprend l'étape : ses beats ratés repartent.
            resume_failed(r, now, false);
            Ok(true)
        }
        "answer" | "skip" if r.status == "waiting" || r.status == "running" => {
            let step = r.step;
            let target = b.step.clone();
            let q = r
                .questions
                .iter_mut()
                .find(|q| {
                    q.step == step && q.is_open() && target.as_deref().is_none_or(|t| q.beat == t)
                })
                .ok_or("no open question")?;
            if action == "answer" {
                let c = b.choice.ok_or("choice is required")?;
                let Some(info) = q
                    .choice_info
                    .iter()
                    .find(|x| x.value == c)
                    .cloned()
                    .or_else(|| {
                        q.choices.contains(&c).then(|| WfChoice {
                            value: c.clone(),
                            description: None,
                            needs_reason: false,
                        })
                    })
                else {
                    return Err(format!("{c:?} is not one of the choices"));
                };
                let reason = b.reason.filter(|s| !s.trim().is_empty());
                if info.needs_reason && reason.is_none() {
                    return Err(format!("{c} needs a reason."));
                }
                q.answer = Some(c.clone());
                q.reason = reason;
                q.answered_by = b.by.filter(|s| !s.trim().is_empty());
                q.answered_session = b.session.filter(|s| !s.trim().is_empty());
                q.answered_ms = Some(now);
                r.transcript.push(WfEvent {
                    at_ms: now,
                    text: format!("Answered: {c}"),
                });
            } else {
                q.skipped = true;
                q.answered_ms = Some(now);
                r.transcript.push(WfEvent {
                    at_ms: now,
                    text: "Skipped".into(),
                });
            }
            r.status = "running".into();
            Ok(true)
        }
        "signal" if r.status == "running" || r.status == "waiting" => {
            let target = b.step.clone();
            let beat = r
                .beats
                .iter_mut()
                .find(|x| {
                    x.kind == "wait"
                        && x.status == "running"
                        && target.as_deref().is_none_or(|t| x.name == t)
                })
                .ok_or("no step waits for a signal")?;
            beat.status = "done".into();
            beat.end_ms = now;
            beat.said = b.reason.filter(|s| !s.trim().is_empty());
            let name = beat.name.clone();
            r.transcript.push(WfEvent {
                at_ms: now,
                text: format!("{name} got its signal"),
            });
            r.status = "running".into();
            Ok(true)
        }
        "withdraw" if r.status == "waiting" || r.status == "running" => {
            let by =
                b.by.filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "Fondation".into());
            if !withdraw(r, b.step.as_deref(), &by, b.reason, now) {
                return Err("no open question".into());
            }
            r.status = "running".into();
            Ok(true)
        }
        a => Err(format!("cannot {a} a run that is {}", r.status)),
    }
}

// ── Hôte d'agent sur le runtime ──

/// Étape `agent` : un fil dans le premier projet, un tour avec le fournisseur demandé.
pub struct RuntimeAgentHost {
    pub rt: Arc<crate::FondationRuntime>,
}

impl WfAgentHost for RuntimeAgentHost {
    fn start(&self, title: &str, provider: &str, prompt: &str) -> Result<(String, String), String> {
        use fondation_protocol::{
            CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode,
        };
        let rt = &self.rt;
        let project_id = rt
            .store
            .get_shell_snapshot(rt.descriptor())
            .ok()
            .and_then(|s| {
                fondation_orchestrator::default_project(&s.projects, &|id: &str| {
                    rt.is_reserved_project(id)
                })
                .map(|p| p.id.clone())
            })
            .ok_or_else(|| "No project to run the agent in".to_string())?;
        let tid = format!("thr_{}", uuid::Uuid::now_v7().simple());
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("wf_ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.clone(),
                project_id,
                title: title.to_string(),
                provider_instance_id: provider.to_string(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: Some("workflow".into()),
                is_side_chat: false,
            },
        })
        .map_err(|e| e.to_string())?;
        let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("wf_st_{run_id}"),
            command: OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: tid.clone(),
                run_id: run_id.clone(),
                text: prompt.to_string(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        })
        .map_err(|e| e.to_string())?;
        Ok((tid, run_id))
    }

    fn poll(&self, thread_id: &str, run_id: &str) -> AgentPoll {
        use fondation_protocol::{RunState, TurnItemKind};
        let Ok(page) = self.rt.store.get_thread_page(thread_id, None, 40) else {
            return AgentPoll::Running;
        };
        let said = || {
            page.items.iter().rev().find_map(|i| match &i.kind {
                TurnItemKind::AssistantMessage {
                    text,
                    streaming: false,
                } if i.run_id == run_id || run_id.is_empty() => Some(text.clone()),
                _ => None,
            })
        };
        match &page.thread.run_state {
            RunState::Completed { run_id: r, .. } if r == run_id || run_id.is_empty() => {
                AgentPoll::Done(said())
            }
            RunState::Failed {
                run_id: r, code, ..
            } if r == run_id || run_id.is_empty() => AgentPoll::Failed(code.clone()),
            RunState::Cancelled { run_id: r } if r == run_id || run_id.is_empty() => {
                AgentPoll::Failed("The agent was stopped".into())
            }
            _ => AgentPoll::Running,
        }
    }

    fn cancel(&self, thread_id: &str) {
        use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
        let _ = self.rt.dispatch(CommandEnvelope {
            idempotency_key: format!("wf_cancel_{}_{}", thread_id, now_ms()),
            command: OrchestrationCommand::CancelRun {
                thread_id: thread_id.to_string(),
                reason: "workflow_cancel".into(),
            },
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Windows: with the rest of the daemon's data (`--data-dir` too), never in the profile.
    #[cfg(windows)]
    #[test]
    fn workflows_are_in_the_data_folder_windows() {
        let data = Path::new(r"D:\fondation");
        assert_eq!(default_workflows_dir(data), data.join("workflows"));
    }

    fn run_of(steps: Vec<WfStep>) -> WfRun {
        WfRun {
            id: "r".into(),
            workflow: "w".into(),
            file: "w.json".into(),
            status: "running".into(),
            step: 0,
            started_ms: 0,
            updated_ms: 0,
            transcript: vec![],
            questions: vec![],
            beats: vec![],
            detail: None,
            unregistered: false,
            parent_run: None,
            subject: None,
            pauses: 0,
            resumes_at_ms: None,
            steps,
            resume_after_ms: vec![],
            tries: HashMap::new(),
            driver: 0,
        }
    }

    fn body(
        choice: Option<&str>,
        reason: Option<&str>,
        step: Option<&str>,
        by: Option<&str>,
    ) -> ActionBody {
        ActionBody {
            choice: choice.map(String::from),
            reason: reason.map(String::from),
            step: step.map(String::from),
            by: by.map(String::from),
            session: None,
        }
    }

    /// Agent factice : finit au premier sondage, ou échoue si la consigne dit "fail".
    struct FakeHost {
        polls: Mutex<HashMap<String, u32>>,
        cancelled: Mutex<Vec<String>>,
    }
    impl FakeHost {
        fn new() -> Self {
            Self {
                polls: Mutex::new(HashMap::new()),
                cancelled: Mutex::new(vec![]),
            }
        }
    }
    impl WfAgentHost for FakeHost {
        fn start(
            &self,
            _title: &str,
            provider: &str,
            prompt: &str,
        ) -> Result<(String, String), String> {
            if provider != "replay" {
                return Err(format!("{provider} is disabled"));
            }
            Ok((format!("thr_{prompt}"), "run_1".into()))
        }
        fn poll(&self, thread_id: &str, _run_id: &str) -> AgentPoll {
            let mut p = self.polls.lock().unwrap();
            let n = p.entry(thread_id.into()).or_insert(0);
            *n += 1;
            if thread_id.contains("fail") {
                AgentPoll::Failed("provider_error".into())
            } else if *n >= 1 {
                AgentPoll::Done(Some(format!("Reviewed: {thread_id}")))
            } else {
                AgentPoll::Running
            }
        }
        fn cancel(&self, thread_id: &str) {
            self.cancelled.lock().unwrap().push(thread_id.into());
        }
    }

    fn drive(r: &mut WfRun, host: &FakeHost, from: i64, to: i64) {
        let mut agents = HashMap::new();
        let mut t = from;
        while t <= to && (r.status == "running" || r.status == "waiting") {
            tick(r, Some(host), &mut agents, t);
            t += 500;
        }
    }

    #[test]
    fn engine_runs_notes_waits_and_questions() {
        let def = parse_definition(r#"{"name":"Ship","steps":[{"kind":"note","text":"hi"},{"kind":"question","title":"Ship it?","choices":["Ship","Hold"]}]}"#).unwrap();
        let mut r = run_of(def.steps);
        let mut a = HashMap::new();
        tick(&mut r, None, &mut a, 0);
        assert_eq!(r.step, 1);
        tick(&mut r, None, &mut a, 1);
        assert_eq!(r.status, "waiting");
        assert!(apply_action(&mut r, "answer", body(Some("Nope"), None, None, None)).is_err());
        assert!(
            apply_action(
                &mut r,
                "answer",
                body(Some("Ship"), Some("tests pass"), None, Some("Mac"))
            )
            .unwrap()
        );
        assert_eq!(r.questions[0].answer.as_deref(), Some("Ship"));
        assert_eq!(r.questions[0].answered_by.as_deref(), Some("Mac"));
        tick(&mut r, None, &mut a, 2);
        assert_eq!(r.status, "completed");
        assert_eq!(
            r.beats.iter().map(|b| b.kind.as_str()).collect::<Vec<_>>(),
            ["note", "ask"]
        );
    }

    #[test]
    fn stop_resume_cancel() {
        let mut r = run_of(vec![WfStep {
            kind: "wait".into(),
            seconds: 9,
            ..Default::default()
        }]);
        assert!(!apply_action(&mut r, "stop", body(None, None, None, None)).unwrap());
        assert_eq!(r.status, "stopped");
        assert!(apply_action(&mut r, "resume", body(None, None, None, None)).unwrap());
        assert!(!apply_action(&mut r, "cancel", body(None, None, None, None)).unwrap());
        assert!(apply_action(&mut r, "resume", body(None, None, None, None)).is_err());
    }

    #[test]
    fn rejects_bad_definitions_and_paths() {
        assert!(parse_definition(r#"{"name":"","steps":[]}"#).is_err());
        assert!(parse_definition(r#"{"name":"x","steps":[{"kind":"shell"}]}"#).is_err());
        assert!(parse_definition(r#"{"name":"x","steps":[{"kind":"agent"}]}"#).is_err());
        assert!(
            parse_definition(
                r#"{"name":"x","steps":[{"kind":"parallel","steps":[{"kind":"note"}]}]}"#
            )
            .is_err()
        );
        assert!(parse_definition(r#"{"name":"x","steps":[{"kind":"parallel","steps":[{"kind":"note"},{"kind":"parallel","steps":[]}]}]}"#).is_err());
        assert!(
            parse_definition(r#"{"name":"x","steps":[{"kind":"run","file":"../a"}]}"#).is_err()
        );
        assert!(safe_file("../x").is_err());
        assert_eq!(safe_file("nightly").unwrap(), "nightly.json");
    }

    #[test]
    fn parallel_branches_run_together_and_wait_for_all() {
        let def = parse_definition(
            r#"{"name":"P","steps":[{"kind":"parallel","steps":[
            {"kind":"step","name":"Lint","seconds":1,"text":"0 warnings"},
            {"kind":"step","name":"Test","seconds":3,"text":"212 passed"},
            {"kind":"agent","name":"Review","prompt":"review"}]},
            {"kind":"note","text":"Merged"}]}"#,
        )
        .unwrap();
        let host = FakeHost::new();
        let mut r = run_of(def.steps);
        let mut a = HashMap::new();
        tick(&mut r, Some(&host), &mut a, 0);
        assert_eq!(r.beats.len(), 3);
        assert!(r.beats.iter().all(|b| b.parallel && b.status == "running"));
        assert_eq!(r.beats[2].thread_id.as_deref(), Some("thr_review"));
        tick(&mut r, Some(&host), &mut a, 1000);
        assert_eq!(r.beats[0].status, "done");
        assert_eq!(r.beats[2].status, "done");
        assert_eq!(r.beats[2].said.as_deref(), Some("Reviewed: thr_review"));
        assert_eq!(r.beats[1].status, "running");
        assert_eq!(r.step, 0);
        tick(&mut r, Some(&host), &mut a, 3000);
        assert_eq!(r.status, "completed");
        assert_eq!(r.beats.last().unwrap().said.as_deref(), Some("Merged"));
    }

    #[test]
    fn limit_queues_branches_with_places_ahead() {
        let def = parse_definition(r#"{"name":"Q","steps":[{"kind":"parallel","limit":1,"steps":[
            {"kind":"step","name":"A","seconds":1},{"kind":"step","name":"B","seconds":1},{"kind":"step","name":"C","seconds":1}]}]}"#).unwrap();
        let mut r = run_of(def.steps);
        let mut a = HashMap::new();
        tick(&mut r, None, &mut a, 0);
        assert_eq!(r.beats[0].status, "running");
        assert_eq!(
            (r.beats[1].status.as_str(), r.beats[1].ahead),
            ("queued", Some(0))
        );
        assert_eq!(
            (r.beats[2].status.as_str(), r.beats[2].ahead),
            ("queued", Some(1))
        );
        tick(&mut r, None, &mut a, 1000);
        assert_eq!(r.beats[1].status, "running");
        assert_eq!(r.beats[2].ahead, Some(0));
        let host = FakeHost::new();
        drive(&mut r, &host, 1500, 6000);
        assert_eq!(r.status, "completed");
    }

    #[test]
    fn first_wins_withdraws_the_open_question() {
        let def = parse_definition(r#"{"name":"Race","steps":[{"kind":"parallel","first_wins":true,"steps":[
            {"kind":"question","name":"Approve deploy","title":"Deploy now?","choices":["Deploy","Wait"]},
            {"kind":"agent","name":"Canary","prompt":"canary"}]}]}"#).unwrap();
        let host = FakeHost::new();
        let mut r = run_of(def.steps);
        let mut a = HashMap::new();
        tick(&mut r, Some(&host), &mut a, 0);
        assert_eq!(r.status, "waiting");
        tick(&mut r, Some(&host), &mut a, 500);
        let q = &r.questions[0];
        assert_eq!(q.withdrawn_by.as_deref(), Some("Canary"));
        assert_eq!(q.withdrawn_reason.as_deref(), Some("Canary finished first"));
        assert_eq!(r.status, "completed");
    }

    #[test]
    fn withdraw_action_and_answers_in_parallel() {
        let def = parse_definition(r#"{"name":"Two","steps":[{"kind":"parallel","steps":[
            {"kind":"question","name":"Q1","title":"One?","choices":["Yes","No"]},
            {"kind":"question","name":"Q2","title":"Two?","choices":[{"value":"Yes"},{"value":"No","needs_reason":true}]}]}]}"#).unwrap();
        let mut r = run_of(def.steps);
        let mut a = HashMap::new();
        tick(&mut r, None, &mut a, 0);
        assert_eq!(r.questions.len(), 2);
        assert_eq!(r.status, "waiting");
        assert!(
            apply_action(&mut r, "answer", body(Some("No"), None, Some("Q2"), None))
                .unwrap_err()
                .contains("needs a reason")
        );
        assert!(
            apply_action(
                &mut r,
                "answer",
                body(Some("No"), Some("flaky"), Some("Q2"), Some("iPhone"))
            )
            .unwrap()
        );
        assert!(
            apply_action(
                &mut r,
                "withdraw",
                body(None, Some("superseded"), Some("Q1"), Some("Release bot"))
            )
            .unwrap()
        );
        tick(&mut r, None, &mut a, 10);
        assert_eq!(r.status, "completed");
        assert_eq!(r.questions[0].withdrawn_by.as_deref(), Some("Release bot"));
        assert_eq!(r.questions[1].reason.as_deref(), Some("flaky"));
        assert!(apply_action(&mut r, "withdraw", body(None, None, None, None)).is_err());
    }

    #[test]
    fn failed_agent_fails_the_run_and_resume_retries() {
        let def = parse_definition(
            r#"{"name":"F","steps":[{"kind":"agent","name":"Fix","prompt":"fail"}]}"#,
        )
        .unwrap();
        let host = FakeHost::new();
        let mut r = run_of(def.steps);
        drive(&mut r, &host, 0, 2000);
        assert_eq!(r.status, "failed");
        assert_eq!(r.detail.as_deref(), Some("provider_error"));
        assert!(apply_action(&mut r, "resume", body(None, None, None, None)).unwrap());
        assert!(r.beats.is_empty());
        assert_eq!(r.status, "running");
    }

    #[test]
    fn agent_refuses_a_disabled_provider_and_no_host_fails() {
        let def = parse_definition(
            r#"{"name":"F","steps":[{"kind":"agent","provider":"claude-default","prompt":"x"}]}"#,
        )
        .unwrap();
        let host = FakeHost::new();
        let mut r = run_of(def.steps.clone());
        drive(&mut r, &host, 0, 1000);
        assert_eq!(r.status, "failed");
        assert!(r.detail.unwrap().contains("disabled"));
        let mut r = run_of(def.steps);
        tick(&mut r, None, &mut HashMap::new(), 0);
        assert_eq!(r.status, "failed");
    }

    #[test]
    fn question_from_agent_links_its_thread() {
        let def = parse_definition(r#"{"name":"A","steps":[{"kind":"agent","name":"Triage","prompt":"triage"},
            {"kind":"question","title":"Label it?","from_agent":"Triage","choices":["Yes","No"]}]}"#).unwrap();
        let host = FakeHost::new();
        let mut r = run_of(def.steps);
        drive(&mut r, &host, 0, 3000);
        assert_eq!(r.status, "waiting");
        assert_eq!(r.questions[0].thread_id.as_deref(), Some("thr_triage"));
    }

    #[test]
    fn child_run_beat_settles_with_its_child() {
        let def = parse_definition(
            r#"{"name":"Parent","steps":[{"kind":"run","name":"Nightly","file":"nightly.json"}]}"#,
        )
        .unwrap();
        let mut r = run_of(def.steps);
        let out = tick(&mut r, None, &mut HashMap::new(), 0);
        assert_eq!(
            out.children,
            vec![("Nightly".to_string(), "nightly.json".to_string())]
        );
        r.beats[0].child_run = Some("run_c".into());
        let mut st = HashMap::new();
        st.insert("run_c".to_string(), ("completed".to_string(), None));
        settle_children(&mut r, &st, 5);
        tick(&mut r, None, &mut HashMap::new(), 6);
        assert_eq!(r.status, "completed");
    }

    #[test]
    fn cancel_marks_running_beats() {
        let def = parse_definition(r#"{"name":"C","steps":[{"kind":"parallel","steps":[{"kind":"wait","seconds":60},{"kind":"agent","prompt":"x"}]}]}"#).unwrap();
        let host = FakeHost::new();
        let mut r = run_of(def.steps);
        tick(&mut r, Some(&host), &mut HashMap::new(), 0);
        apply_action(&mut r, "cancel", body(None, None, None, None)).unwrap();
        assert!(r.beats.iter().all(|b| b.status == "failed"));
    }

    fn failing_run(resume_after: &str) -> (WfRun, FakeHost) {
        let def = parse_definition(&format!(
            r#"{{"name":"R","resumeAfter":{resume_after},"steps":[{{"kind":"note","text":"kept"}},{{"kind":"agent","name":"Fix","prompt":"fail"}}]}}"#
        ))
        .unwrap();
        let mut r = run_of(def.steps.clone());
        r.resume_after_ms = def.resume_after_ms();
        (r, FakeHost::new())
    }

    #[test]
    fn durations_and_default_resume_policy() {
        assert_eq!(duration_ms("5 minutes"), Some(300_000));
        assert_eq!(duration_ms("1 hour"), Some(3_600_000));
        assert_eq!(duration_ms("30s"), Some(30_000));
        assert_eq!(duration_ms("500 ms"), Some(500));
        assert_eq!(duration_ms("soon"), None);
        let def = parse_definition(r#"{"name":"D","steps":[]}"#).unwrap();
        assert_eq!(def.resume_after_ms(), vec![300_000, 1_200_000, 4_800_000]);
        let off = parse_definition(r#"{"name":"D","resumeAfter":[],"steps":[]}"#).unwrap();
        assert!(off.resume_after_ms().is_empty());
        let err =
            parse_definition(r#"{"name":"D","resumeAfter":["later"],"steps":[]}"#).unwrap_err();
        assert!(err.contains("resumeAfter"), "{err}");
    }

    #[test]
    fn failed_step_pauses_and_schedules_each_retry_then_waits_for_a_person() {
        let (mut r, host) = failing_run(r#"["10 seconds","1 minute"]"#);
        drive(&mut r, &host, 0, 2_000);
        assert_eq!(r.status, "failed");
        assert_eq!(r.pauses, 1);
        let paused_at = r.updated_ms;
        assert_eq!(r.resumes_at_ms, Some(paused_at + 10_000));
        assert!(!retry_due(&r, paused_at + 9_999));
        assert!(retry_due(&r, paused_at + 10_000));
        resume_failed(&mut r, paused_at + 10_000, true);
        assert_eq!(r.transcript.last().unwrap().text, "Tried again by itself");
        // Ce qui a fini avant est gardé ; seule l'étape ratée repart, en 2e essai.
        assert_eq!(r.beats.len(), 1);
        drive(&mut r, &host, 20_000, 22_000);
        assert_eq!(r.pauses, 2);
        assert_eq!(r.beats.last().unwrap().attempts, 2);
        assert_eq!(r.resumes_at_ms, Some(r.updated_ms + 60_000));
        let due = r.updated_ms + 60_000;
        resume_failed(&mut r, due, true);
        drive(&mut r, &host, 90_000, 92_000);
        // Plus de délai : le run attend qu'on le reprenne.
        assert_eq!(r.pauses, 3);
        assert_eq!(r.resumes_at_ms, None);
        assert!(!retry_due(&r, i64::MAX));
        assert_eq!(r.beats.last().unwrap().attempts, 3);
    }

    #[test]
    fn stop_and_cancel_end_the_automatic_retry_and_resume_now_works() {
        let (mut r, host) = failing_run(r#"["5 minutes"]"#);
        drive(&mut r, &host, 0, 2_000);
        assert!(r.resumes_at_ms.is_some());
        assert!(!apply_action(&mut r, "stop", body(None, None, None, None)).unwrap());
        assert_eq!(r.status, "stopped");
        assert_eq!(r.resumes_at_ms, None);
        assert!(apply_action(&mut r, "resume", body(None, None, None, None)).unwrap());
        assert_eq!(r.transcript.last().unwrap().text, "Resumed");
        drive(&mut r, &host, 3_000, 5_000);
        assert_eq!(r.pauses, 2);
        assert_eq!(r.resumes_at_ms, None, "only one delay was given");
        let (mut r, host) = failing_run(r#"["5 minutes"]"#);
        drive(&mut r, &host, 0, 2_000);
        apply_action(&mut r, "cancel", body(None, None, None, None)).unwrap();
        assert_eq!(
            (r.status.as_str(), r.resumes_at_ms, r.pauses),
            ("cancelled", None, 0)
        );
    }

    #[test]
    fn a_finished_step_resets_the_pause_count() {
        let def = parse_definition(r#"{"name":"P","steps":[{"kind":"agent","name":"Fix","prompt":"fail"},{"kind":"note","text":"after"}]}"#).unwrap();
        let host = FakeHost::new();
        let mut r = run_of(def.steps.clone());
        r.resume_after_ms = def.resume_after_ms();
        drive(&mut r, &host, 0, 1_000);
        assert_eq!(
            (r.pauses, r.resumes_at_ms),
            (1, Some(r.updated_ms + 300_000))
        );
        // La 2e pause d'affilée attend 20 minutes.
        resume_failed(&mut r, 2_000, true);
        drive(&mut r, &host, 2_000, 3_000);
        assert_eq!(
            (r.pauses, r.resumes_at_ms),
            (2, Some(r.updated_ms + 1_200_000))
        );
        // L'étape réussit cette fois : le compteur repart de zéro.
        r.steps[0].prompt = "ok".into();
        resume_failed(&mut r, 4_000, false);
        drive(&mut r, &host, 4_000, 6_000);
        assert_eq!(r.status, "completed");
        assert_eq!((r.pauses, r.resumes_at_ms), (0, None));
    }

    #[test]
    fn until_waits_for_a_signal() {
        let def = parse_definition(r#"{"name":"U","steps":[{"kind":"until","text":"CI green"},{"kind":"note","text":"after"}]}"#).unwrap();
        let mut r = run_of(def.steps);
        tick(&mut r, None, &mut HashMap::new(), 0);
        tick(&mut r, None, &mut HashMap::new(), 60_000);
        assert_eq!(r.beats[0].kind, "wait");
        assert_eq!(r.beats[0].status, "running");
        assert!(apply_action(&mut r, "signal", body(None, None, Some("Other"), None)).is_err());
        assert!(
            apply_action(
                &mut r,
                "signal",
                body(None, Some("Build 812 passed"), Some("CI green"), None)
            )
            .unwrap()
        );
        tick(&mut r, None, &mut HashMap::new(), 61_000);
        assert_eq!(r.beats[0].said.as_deref(), Some("Build 812 passed"));
        assert_eq!(r.status, "completed");
    }
}
