//! The daemon of this machine, reached without pairing: the app reads the API token of the data
//! folder, as the Mac app does (`LocalDaemonToken.swift`) and as the daemon's own command line
//! does (`fondationd/src/cli_daemon.rs`).
//!
//! What is read, in the data folder: `daemon.json` (the port, written once the daemon listens),
//! `identity.json` (its environment id) and `api-token`. The token is held in memory only,
//! never logged, never put in the `SecureStore`, and only ever sent to `127.0.0.1`.
//!
//! Before the token is sent to a port, what listens there must answer `/api/health` with the
//! identity of the folder: a `daemon.json` left by a daemon that was killed names a port that
//! any program may have taken since. Windows also wants the folder's lock held, which no other
//! account can do in a private folder. The proof is asked again after `PROOF_TTL`, and at once
//! after a refused connection or token, so a daemon that restarts on another port, or with
//! another token, is followed.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::client::FondationClient;
use crate::error::ClientError;
use crate::transport::{Endpoint, HttpTransport, loopback_client, read_capped};

const SIDECAR_FILE: &str = "daemon.json";
const IDENTITY_FILE: &str = "identity.json";
const TOKEN_FILE: &str = "api-token";
/// The daemon refuses a shorter token (`local_guard::read_token`).
const TOKEN_MIN: usize = 16;
/// How long a proven identity stands for the next requests.
const PROOF_TTL: Duration = Duration::from_secs(5);
const HEALTH_TIMEOUT: Duration = Duration::from_secs(3);

struct Proven {
    port: u16,
    endpoint: Endpoint,
    at: Instant,
}

pub(crate) struct LocalDaemon {
    dir: PathBuf,
    http: reqwest::Client,
    proven: tokio::sync::Mutex<Option<Proven>>,
}

fn json_file(path: &Path) -> Option<Value> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

/// Port of the daemon named by the `daemon.json` of `dir`.
fn sidecar_port(dir: &Path) -> Option<u16> {
    let port = json_file(&dir.join(SIDECAR_FILE))?.get("port")?.as_u64()?;
    u16::try_from(port).ok().filter(|p| *p != 0)
}

fn environment_id(dir: &Path) -> Option<String> {
    json_file(&dir.join(IDENTITY_FILE))?
        .get("environment_id")?
        .as_str()
        .filter(|id| !id.is_empty())
        .map(str::to_string)
}

/// The API token of `dir`, by the daemon's rules. The error never quotes the file.
fn read_token(dir: &Path) -> Result<String, ClientError> {
    let path = dir.join(TOKEN_FILE);
    #[cfg(windows)]
    if let Ok(Some(_)) = fondation_platform::secret_file::foreign_owner(&path) {
        return Err(ClientError::Trust {
            detail: "the API token file of this data folder belongs to another account".into(),
        });
    }
    let text = std::fs::read_to_string(&path).map_err(|e| ClientError::Network {
        detail: format!(
            "the API token of the local daemon cannot be read: {}",
            e.kind()
        ),
    })?;
    let token = text.trim();
    if token.len() < TOKEN_MIN {
        return Err(ClientError::network(
            "the API token file of the local daemon is damaged",
        ));
    }
    Ok(token.to_string())
}

fn not_running() -> ClientError {
    ClientError::network("the local daemon is not running")
}

impl LocalDaemon {
    pub fn new(dir: PathBuf) -> Result<Arc<Self>, ClientError> {
        Ok(Arc::new(Self {
            // One name for one folder, whatever path led to it.
            dir: std::fs::canonicalize(&dir).unwrap_or(dir),
            http: loopback_client(HEALTH_TIMEOUT, Default::default())?,
            proven: tokio::sync::Mutex::new(None),
        }))
    }

    pub fn identity(&self) -> String {
        format!("local:{}", self.dir.display())
    }

    /// Cache key: the environment of the folder, known even while the daemon is down.
    pub fn cache_key(&self) -> String {
        match environment_id(&self.dir) {
            Some(id) => format!("local:{id}"),
            None => self.identity(),
        }
    }

    /// Base URL and token of the running daemon. `again`: forget what was proven before.
    pub async fn endpoint(&self, again: bool) -> Result<Endpoint, ClientError> {
        let mut proven = self.proven.lock().await;
        let port = sidecar_port(&self.dir);
        if let Some(p) = proven.as_ref()
            && !again
            && Some(p.port) == port
            && p.at.elapsed() < PROOF_TTL
        {
            return Ok(p.endpoint.clone());
        }
        *proven = None;
        let port = port.ok_or_else(not_running)?;
        self.prove(port).await?;
        let endpoint = Endpoint {
            base: format!("http://127.0.0.1:{port}"),
            bearer: Some(read_token(&self.dir)?),
        };
        *proven = Some(Proven {
            port,
            endpoint: endpoint.clone(),
            at: Instant::now(),
        });
        Ok(endpoint)
    }

    /// Checks, without any credential, that the daemon of this folder listens on `port`.
    async fn prove(&self, port: u16) -> Result<(), ClientError> {
        #[cfg(windows)]
        if !fondation_platform::daemon::data_dir_locked(&self.dir) {
            return Err(not_running());
        }
        let want = environment_id(&self.dir).ok_or_else(not_running)?;
        let answer = self
            .http
            .get(format!("http://127.0.0.1:{port}/api/health"))
            .send()
            .await
            .map_err(|_| not_running())?;
        let health: Value = match answer.status().is_success() {
            true => {
                serde_json::from_slice(&read_capped(answer, 1 << 20).await?).unwrap_or(Value::Null)
            }
            false => Value::Null,
        };
        if health["environment_id"].as_str() == Some(want.as_str()) {
            Ok(())
        } else {
            tracing::warn!(
                port,
                "the port of the local daemon answers with another identity"
            );
            Err(ClientError::network(
                "another program answers on the port of the local daemon",
            ))
        }
    }
}

/// Where a daemon of this machine keeps its data when the app names no folder: the daemon's
/// default, then on a Mac the folder of the Mac app.
#[cfg(not(target_os = "android"))]
fn default_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = fondation_platform::paths::default_data_dir()
        .into_iter()
        .collect();
    if cfg!(target_os = "macos")
        && let Some(home) = std::env::var_os("HOME")
    {
        dirs.push(PathBuf::from(home).join("Library/Application Support/Fondation"));
    }
    dirs
}

#[cfg(target_os = "android")]
fn default_dirs() -> Vec<PathBuf> {
    Vec::new()
}

/// The folder to follow. With a port, the folder whose `daemon.json` names it; without one, the
/// first folder with a running daemon, else the first folder (the daemon may start later).
fn choose_dir(dirs: Vec<PathBuf>, port: Option<u16>) -> Result<PathBuf, ClientError> {
    let found = match port {
        Some(p) => dirs.iter().find(|d| sidecar_port(d) == Some(p)),
        None => dirs
            .iter()
            .find(|d| sidecar_port(d).is_some())
            .or(dirs.first()),
    };
    found.cloned().ok_or_else(|| {
        ClientError::invalid_state(match port {
            Some(_) => "no data folder names a local daemon on this port",
            None => "no local daemon on this platform",
        })
    })
}

#[uniffi::export]
impl FondationClient {
    /// Attaches to the daemon of this machine, without pairing. `data_dir`: its data folder
    /// (default: the daemon's own, `%LOCALAPPDATA%\Fondation\data` on Windows,
    /// `~/.fondation/userdata` elsewhere, then the Mac app's). `port`: only the folder whose
    /// running daemon listens there. The folder is what the client follows from then on: a daemon
    /// that restarts on another port or with another token is found again by itself.
    ///
    /// Like `attach`, a daemon that is not running is an error but leaves the client attached:
    /// `start()` waits for it. `InvalidState`: no folder fits (always on Android); nothing
    /// changed. `Trust`: the token file belongs to another account of this PC.
    pub async fn attach_local(
        &self,
        port: Option<u16>,
        data_dir: Option<String>,
    ) -> Result<(), ClientError> {
        let dirs = match data_dir.filter(|d| !d.is_empty()) {
            Some(d) if Path::new(&d).is_absolute() => vec![PathBuf::from(d)],
            Some(_) => {
                return Err(ClientError::bad_argument(
                    "the data folder must be absolute",
                ));
            }
            None => default_dirs(),
        };
        let daemon = LocalDaemon::new(choose_dir(dirs, port)?)?;
        let key = daemon.cache_key();
        let transport = Arc::new(HttpTransport::local(daemon)?);
        self.attach_transport(transport, key.clone(), vec![key], None)
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir_with(port: Option<&str>) -> tempfile::TempDir {
        let d = tempfile::tempdir().unwrap();
        if let Some(p) = port {
            std::fs::write(d.path().join(SIDECAR_FILE), p).unwrap();
        }
        d
    }

    #[test]
    fn the_folder_is_chosen_by_port_or_by_a_running_daemon() {
        let idle = dir_with(None);
        let live = dir_with(Some(r#"{"pid":1,"port":7480}"#));
        let dirs = || vec![idle.path().to_path_buf(), live.path().to_path_buf()];
        assert_eq!(choose_dir(dirs(), None).unwrap(), live.path());
        assert_eq!(choose_dir(dirs(), Some(7480)).unwrap(), live.path());
        assert!(matches!(
            choose_dir(dirs(), Some(7481)),
            Err(ClientError::InvalidState { .. })
        ));
        // Nothing runs: the first folder is followed until its daemon starts.
        let one = vec![idle.path().to_path_buf()];
        assert_eq!(choose_dir(one, None).unwrap(), idle.path());
        assert!(matches!(
            choose_dir(Vec::new(), None),
            Err(ClientError::InvalidState { .. })
        ));
    }

    #[test]
    fn odd_sidecars_name_no_port() {
        for bad in ["", "garbage", "{}", r#"{"port":0}"#, r#"{"port":70000}"#] {
            assert_eq!(sidecar_port(dir_with(Some(bad)).path()), None, "{bad}");
        }
    }

    #[test]
    fn a_short_or_missing_token_is_refused_without_quoting_it() {
        let d = dir_with(None);
        assert!(read_token(d.path()).is_err());
        std::fs::write(d.path().join(TOKEN_FILE), "short-secret").unwrap();
        let err = read_token(d.path()).unwrap_err().to_string();
        assert!(!err.contains("short-secret"), "{err}");
        std::fs::write(d.path().join(TOKEN_FILE), " 0123456789abcdef \n").unwrap();
        assert_eq!(read_token(d.path()).unwrap(), "0123456789abcdef");
    }
}
