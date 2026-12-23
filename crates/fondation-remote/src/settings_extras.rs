//! Settings extras: live process tree and signals, in-memory resource history,
//! and scoped pairing links ("Create link" with a client label and permissions).
//!
//! Process data comes from `ps` so no extra dependency is needed (Windows: from the system, see
//! `windows_processes`). Only descendants of the daemon process are listed or signalled.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_auth::PairingPayload;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{FondationRuntime, detect_tailscale_ip_passive, now_ms};

/// One row of the live process tree.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ProcessRow {
    pub pid: u32,
    pub ppid: u32,
    pub cpu: f64,
    pub rss_kb: u64,
    pub elapsed: String,
    pub command: String,
}

/// Parses `ps -axo pid=,ppid=,%cpu=,rss=,etime=,command=` output.
#[cfg(any(not(windows), test))]
pub fn parse_ps(out: &str) -> Vec<ProcessRow> {
    out.lines()
        .filter_map(|line| {
            let mut it = line.split_whitespace();
            let pid = it.next()?.parse().ok()?;
            let ppid = it.next()?.parse().ok()?;
            let cpu = it.next()?.parse().ok()?;
            let rss_kb = it.next()?.parse().ok()?;
            let elapsed = it.next()?.to_string();
            let command = it.collect::<Vec<_>>().join(" ");
            Some(ProcessRow {
                pid,
                ppid,
                cpu,
                rss_kb,
                elapsed,
                command,
            })
        })
        .collect()
}

/// Keeps only the descendants of `root` (root excluded), parents before children.
pub fn descendants(rows: &[ProcessRow], root: u32) -> Vec<ProcessRow> {
    let mut children: HashMap<u32, Vec<&ProcessRow>> = HashMap::new();
    for r in rows {
        children.entry(r.ppid).or_default().push(r);
    }
    let mut out = Vec::new();
    let mut stack = vec![root];
    while let Some(p) = stack.pop() {
        if let Some(kids) = children.get(&p) {
            for k in kids {
                if k.pid != root && !out.iter().any(|o: &ProcessRow| o.pid == k.pid) {
                    out.push((*k).clone());
                    stack.push(k.pid);
                }
            }
        }
    }
    out
}

/// Windows: `Err` when the processes cannot be read. The routes say so (503) and the history keeps
/// no sample: an empty list or a zero would read as "nothing runs".
#[cfg(windows)]
pub(crate) fn ps_snapshot() -> Result<Vec<ProcessRow>, String> {
    crate::windows_processes::rows(std::process::id()).map_err(|e| e.to_string())
}

#[cfg(not(windows))]
pub(crate) fn ps_snapshot() -> Result<Vec<ProcessRow>, String> {
    Ok(ps_rows())
}

/// The rows of `ps`, off the async threads.
async fn processes() -> Result<Vec<ProcessRow>, String> {
    tokio::task::spawn_blocking(ps_snapshot)
        .await
        .unwrap_or_else(|_| Ok(Vec::new()))
}

fn unreadable(why: String) -> (StatusCode, String) {
    (
        StatusCode::SERVICE_UNAVAILABLE,
        format!("The processes of this machine could not be read: {why}"),
    )
}

#[cfg(not(windows))]
fn ps_rows() -> Vec<ProcessRow> {
    let out = std::process::Command::new("ps")
        .args(["-axo", "pid=,ppid=,%cpu=,rss=,etime=,command="])
        .output();
    match out {
        // La commande `ps` elle-même est un enfant du serveur : on la retire de la liste.
        Ok(o) => parse_ps(&String::from_utf8_lossy(&o.stdout))
            .into_iter()
            .filter(|r| !r.command.starts_with("ps -axo pid="))
            .collect(),
        Err(_) => Vec::new(),
    }
}

pub use fondation_runtime::server::connection_scopes::scopes_for;

#[derive(Debug, Clone, Serialize)]
pub struct ResourceSample {
    pub t_ms: i64,
    pub cpu: f64,
    pub rss_kb: u64,
    pub processes: usize,
}

struct Sampler {
    samples: Mutex<VecDeque<ResourceSample>>,
    /// Last `GET /api/resources`, in ms.
    last_read_ms: AtomicI64,
    running: AtomicBool,
}

const SAMPLE_EVERY: Duration = Duration::from_secs(5);
const RETAIN: usize = 720; // one hour at 5 s
/// The sampler stops this long after the last read (it samples only while diagnostics is
/// open). Before, it ran `ps` every 5 s until the daemon exited.
const IDLE_STOP_MS: i64 = 120_000;

fn sampler() -> &'static Sampler {
    static S: OnceLock<Sampler> = OnceLock::new();
    S.get_or_init(|| Sampler {
        samples: Mutex::new(VecDeque::new()),
        last_read_ms: AtomicI64::new(0),
        running: AtomicBool::new(false),
    })
}

/// Notes a read and starts the sampling loop if it is not running.
fn sampler_read() -> &'static Sampler {
    let s = sampler();
    s.last_read_ms.store(now_ms(), Ordering::Relaxed);
    if !s.running.swap(true, Ordering::AcqRel) {
        tokio::spawn(sample_while_read(s));
    }
    s
}

fn sampler_idle(s: &Sampler) -> bool {
    now_ms() - s.last_read_ms.load(Ordering::Relaxed) > IDLE_STOP_MS
}

async fn sample_while_read(s: &'static Sampler) {
    loop {
        if sampler_idle(s) {
            s.running.store(false, Ordering::Release);
            // A read that landed meanwhile saw `running` still set: take the loop back.
            if sampler_idle(s) || s.running.swap(true, Ordering::AcqRel) {
                return;
            }
        }
        let root = std::process::id();
        let Ok(rows) = processes().await else {
            tokio::time::sleep(SAMPLE_EVERY).await;
            continue;
        };
        let own = rows.iter().find(|r| r.pid == root).cloned();
        let kids = descendants(&rows, root);
        let cpu = kids.iter().map(|r| r.cpu).sum::<f64>() + own.as_ref().map_or(0.0, |r| r.cpu);
        let rss = kids.iter().map(|r| r.rss_kb).sum::<u64>() + own.as_ref().map_or(0, |r| r.rss_kb);
        {
            let mut q = s.samples.lock();
            q.push_back(ResourceSample {
                t_ms: now_ms(),
                cpu,
                rss_kb: rss,
                processes: kids.len() + 1,
            });
            while q.len() > RETAIN {
                q.pop_front();
            }
        }
        tokio::time::sleep(SAMPLE_EVERY).await;
    }
}

async fn api_processes() -> Result<Json<Value>, (StatusCode, String)> {
    let root = std::process::id();
    let rows = processes().await.map_err(unreadable)?;
    Ok(Json(
        json!({ "server_pid": root, "processes": descendants(&rows, root) }),
    ))
}

#[derive(Deserialize)]
struct SignalBody {
    signal: String,
}

/// "Kill" with SIGINT or SIGKILL; refuses anything that is not a descendant of the daemon.
async fn api_signal(
    Path(pid): Path<u32>,
    Json(b): Json<SignalBody>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let sig = match b.signal.as_str() {
        "SIGINT" => Signal::Int,
        "SIGKILL" => Signal::Kill,
        _ => {
            return Err((
                StatusCode::BAD_REQUEST,
                "signal must be SIGINT or SIGKILL".into(),
            ));
        }
    };
    if cfg!(windows) && matches!(sig, Signal::Int) {
        return Err((
            StatusCode::CONFLICT,
            "Windows cannot interrupt a single process. Use Kill.".into(),
        ));
    }
    let root = std::process::id();
    let rows = processes().await.map_err(unreadable)?;
    if !descendants(&rows, root).iter().any(|r| r.pid == pid) {
        return Err((
            StatusCode::NOT_FOUND,
            "The process is not a child of the Fondation server. It might already have exited."
                .into(),
        ));
    }
    // kill(2) from this process, the parent: a `kill` child process is a sibling of the target,
    // which a sandbox may forbid to signal, and the binary may be missing.
    if send_signal(pid, sig) {
        Ok(Json(json!({ "pid": pid, "signal": b.signal })))
    } else {
        Err((StatusCode::CONFLICT, "Could not confirm signal".into()))
    }
}

#[derive(Clone, Copy)]
enum Signal {
    Int,
    Kill,
}

/// SIGKILL goes through `fondation_platform::process::signal_pid` (TerminateProcess on
/// Windows), which refuses PIDs 0 and 1. SIGINT has no per-PID equivalent on Windows.
fn send_signal(pid: u32, sig: Signal) -> bool {
    match sig {
        Signal::Kill => fondation_platform::process::signal_pid(pid, false).is_ok(),
        Signal::Int => send_sigint(pid),
    }
}

#[cfg(unix)]
fn send_sigint(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else {
        return false;
    };
    if pid <= 1 {
        return false;
    }
    // SAFETY: kill(2) takes plain integers and touches no memory.
    unsafe { libc::kill(pid, libc::SIGINT) == 0 }
}

#[cfg(not(unix))]
fn send_sigint(_pid: u32) -> bool {
    false
}

#[derive(Deserialize)]
struct HistoryQuery {
    window_secs: Option<u64>,
}

async fn api_resources(Query(q): Query<HistoryQuery>) -> Json<Value> {
    let s = sampler_read();
    let window = q.window_secs.unwrap_or(900).clamp(60, 3600);
    let since = now_ms() - (window as i64) * 1000;
    let samples: Vec<ResourceSample> = s
        .samples
        .lock()
        .iter()
        .filter(|x| x.t_ms >= since)
        .cloned()
        .collect();
    Json(
        json!({ "interval_secs": SAMPLE_EVERY.as_secs(), "window_secs": window, "samples": samples }),
    )
}

#[derive(Deserialize)]
struct ScopedPairQuery {
    label: Option<String>,
    scopes: Option<String>,
    host: Option<String>,
}

/// "Create link": a pairing link whose ticket carries the client label and the chosen scopes.
async fn api_scoped_pair(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<ScopedPairQuery>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let scopes = scopes_for(q.scopes.as_deref().unwrap_or("all"));
    if scopes.is_empty() {
        return Err((
            StatusCode::BAD_REQUEST,
            "Choose at least one permission.".into(),
        ));
    }
    let label = q
        .label
        .filter(|l| !l.trim().is_empty())
        .unwrap_or_else(|| "paired-client".into());
    let host = q
        .host
        .or_else(detect_tailscale_ip_passive)
        .unwrap_or_else(|| "127.0.0.1".into());
    let secret = rt.tickets.mint(label.clone(), scopes.clone(), 3600);
    let payload = PairingPayload {
        environment_id: rt.identity.environment_id.clone(),
        endpoint: format!("http://{}:{}", host, rt.http_port),
        host_pubkey_b64: rt.identity.public_key_b64(),
        secret: secret.clone(),
    };
    let code: String = secret
        .trim_start_matches("tkt_")
        .chars()
        .take(8)
        .collect::<String>()
        .to_uppercase();
    codes()
        .lock()
        .insert(code.clone(), (payload.to_uri(), now_ms() + 3_600_000));
    Ok(Json(json!({
        "uri": payload.to_uri(),
        "code": code,
        "label": label,
        "scopes": scopes,
        "fingerprint": rt.identity.fingerprint(),
    })))
}

/// Codes d'appairage courts (« Pairing code ») : code → (lien complet, expiration en ms).
fn codes() -> &'static Mutex<HashMap<String, (String, i64)>> {
    static C: OnceLock<Mutex<HashMap<String, (String, i64)>>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Échange un code saisi dans « Add environment > Remote link » contre le lien complet. Usage unique.
pub fn redeem_code(code: &str) -> Option<String> {
    let mut m = codes().lock();
    let now = now_ms();
    m.retain(|_, (_, exp)| *exp > now);
    m.remove(&code.trim().to_uppercase()).map(|(uri, _)| uri)
}

#[derive(Deserialize)]
struct RedeemQuery {
    code: String,
}

async fn api_redeem(Query(q): Query<RedeemQuery>) -> Result<Json<Value>, (StatusCode, String)> {
    redeem_code(&q.code)
        .map(|uri| Json(json!({ "uri": uri })))
        .ok_or((
            StatusCode::NOT_FOUND,
            "Unknown or expired pairing code.".into(),
        ))
}

pub fn settings_extras_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/diagnostics/processes", get(api_processes))
        .route("/api/diagnostics/processes/{pid}/signal", post(api_signal))
        .route("/api/diagnostics/resources", get(api_resources))
        .route("/api/pair/scoped", get(api_scoped_pair))
        .route("/api/pair/redeem", get(api_redeem))
        .with_state(Arc::clone(&rt))
        .merge(crate::resource_telemetry::router())
        // `POST /api/pair/exchange`, `GET /api/pair/clients`, `DELETE /api/pair/clients/{id}`.
        .merge(crate::local_guard::client_pairing::client_pairing_router(
            rt,
        ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::AuthScope;

    #[test]
    fn parses_ps_and_keeps_descendants_only() {
        let out = "  1     0  0.0  1000 10-00:00:00 /sbin/launchd\n 50     1  1.5 20000    01:00 /usr/local/bin/fondationd --port 7433\n 60    50  3.0  5000    00:30 codex app-server\n 61    60  0.5  1200    00:10 /bin/zsh -l\n 70     1  9.9  9999    00:05 /Applications/Other.app\n";
        let rows = parse_ps(out);
        assert_eq!(rows.len(), 5);
        assert_eq!(rows[1].command, "/usr/local/bin/fondationd --port 7433");
        let d = descendants(&rows, 50);
        let pids: Vec<u32> = d.iter().map(|r| r.pid).collect();
        assert_eq!(pids, vec![60, 61]);
        assert!(descendants(&rows, 61).is_empty());
    }

    #[test]
    fn read_only_scopes_never_write() {
        let s = scopes_for("read-only");
        assert!(s.contains(&AuthScope::OrchestrationRead));
        assert!(!s.contains(&AuthScope::OrchestrationOperate));
        assert!(!s.contains(&AuthScope::SettingsWrite));
        assert!(scopes_for("").is_empty());
        assert_eq!(scopes_for("all").len(), AuthScope::ALL.len());
        // duplicates collapse
        let t = scopes_for("read-only,threads");
        assert_eq!(
            t.iter()
                .filter(|x| **x == AuthScope::OrchestrationRead)
                .count(),
            1
        );
    }

    #[test]
    fn pairing_code_is_single_use_and_case_insensitive() {
        codes().lock().insert(
            "ABCD1234".into(),
            ("fondation://pair?env=x".into(), now_ms() + 60_000),
        );
        codes().lock().insert(
            "OLD00000".into(),
            ("fondation://pair?env=old".into(), now_ms() - 1),
        );
        assert_eq!(
            redeem_code(" abcd1234 ").as_deref(),
            Some("fondation://pair?env=x")
        );
        assert!(redeem_code("ABCD1234").is_none());
        assert!(redeem_code("OLD00000").is_none());
    }

    #[tokio::test]
    async fn signal_refuses_non_descendant() {
        // pid 1 (launchd/init) is never a child of the test process.
        let r = api_signal(
            Path(1),
            Json(SignalBody {
                signal: "SIGKILL".into(),
            }),
        )
        .await;
        assert_eq!(r.unwrap_err().0, StatusCode::NOT_FOUND);
        let r = api_signal(
            Path(1),
            Json(SignalBody {
                signal: "SIGHUP".into(),
            }),
        )
        .await;
        assert_eq!(r.unwrap_err().0, StatusCode::BAD_REQUEST);
        let body = SignalBody {
            signal: "SIGINT".into(),
        };
        let want = if cfg!(windows) {
            StatusCode::CONFLICT
        } else {
            StatusCode::NOT_FOUND
        };
        let r = api_signal(Path(1), Json(body)).await;
        assert_eq!(r.unwrap_err().0, want);
    }

    #[tokio::test]
    #[allow(clippy::zombie_processes)]
    async fn signal_kills_own_child() {
        #[cfg(windows)]
        let mut child = std::process::Command::new("ping.exe")
            .args(["-n", "30", "127.0.0.1"])
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        #[cfg(not(windows))]
        let mut child = std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let pid = child.id();
        let listed = api_processes().await.unwrap().0;
        let listed = listed["processes"].as_array().unwrap();
        // Windows needs no `ps`: the child is always there.
        assert!(!cfg!(windows) || listed.iter().any(|p| p["pid"] == pid));
        if !ps_snapshot().unwrap().iter().any(|r| r.pid == pid) {
            // `ps` is restricted (sandboxed runner): nothing to verify here.
            let _ = child.kill();
            return;
        }
        let r = api_signal(
            Path(pid),
            Json(SignalBody {
                signal: "SIGKILL".into(),
            }),
        )
        .await;
        assert!(r.is_ok(), "{:?}", r.err());
        let status = child.wait().unwrap();
        assert!(!status.success());
    }
}
