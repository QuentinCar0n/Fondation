use std::io;
#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

#[cfg(unix)]
use rand::RngCore;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};

use super::protocol::*;
use crate::model::BotWorkspace;
use crate::paths::{socket_path, token_path};

const TOOL_TIMEOUT: Duration = Duration::from_secs(60);
const SHORT_TIMEOUT: Duration = Duration::from_secs(10);

fn timeout_for(req: &HelperRequest) -> Duration {
    if is_short_request(&req.tool) {
        SHORT_TIMEOUT
    } else if matches!(req.workspace, BotWorkspace::Vm { .. }) {
        // Past the host helper's own wait for the guest (I2).
        Duration::from_secs(VM_TOOL_TIMEOUT_SECS)
    } else {
        TOOL_TIMEOUT
    }
}

#[async_trait::async_trait]
pub trait HelperClient: Send + Sync {
    async fn call(&self, req: HelperRequest) -> Result<HelperResponse, HelperError>;
}

fn unavailable(e: impl std::fmt::Display) -> HelperError {
    HelperError::HelperUnavailable(e.to_string())
}

fn parse_reply(line: &str, id: &str, tool: &str) -> Result<HelperResponse, HelperError> {
    let resp: HelperResponse = serde_json::from_str(line.trim())
        .map_err(|e| HelperError::Protocol(format!("bad reply: {e}")))?;
    if resp.id != id {
        return Err(HelperError::Protocol("reply id mismatch".into()));
    }
    if resp.ok {
        return Ok(resp);
    }
    Err(match &resp.error {
        Some(body) => HelperError::from_body_for(tool, body),
        None => HelperError::Protocol("error reply without body".into()),
    })
}

fn encode(req: &HelperRequest) -> Result<String, HelperError> {
    let mut line = serde_json::to_string(req).map_err(|e| HelperError::Protocol(e.to_string()))?;
    line.push('\n');
    Ok(line)
}

/// One Unix socket connection per request: write a line, read a line. Unix only: the helper is
/// a Mac app.
#[cfg(unix)]
pub struct SocketHelperClient {
    socket: PathBuf,
    token: String,
}

#[cfg(unix)]
impl SocketHelperClient {
    /// Writes a fresh 64 hex token (file 0600, parent folder 0700).
    ///
    /// Never through a link: a token path that is a symlink (`O_NOFOLLOW`), a hard link (more
    /// than one name) or not a regular file is refused before anything is written, so a daemon
    /// on another data directory cannot overwrite the token of the app's daemon (final review
    /// I2, defence in depth; the helper's kernel lock check is the real gate).
    pub fn new(socket: PathBuf, token_path: &Path) -> io::Result<Self> {
        use std::os::unix::fs::MetadataExt;
        let mut bytes = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut bytes);
        let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
        if let Some(dir) = token_path.parent() {
            std::fs::create_dir_all(dir)?;
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
        }
        // No truncation at open: the checks below run on the opened file first.
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(token_path)?;
        let meta = f.metadata()?;
        if !meta.file_type().is_file() || meta.nlink() != 1 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "computer.token is not a plain file",
            ));
        }
        f.set_len(0)?;
        std::io::Write::write_all(&mut f, token.as_bytes())?;
        f.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        Ok(Self { socket, token })
    }

    async fn exchange(
        &self,
        line: &str,
        id: &str,
        tool: &str,
    ) -> Result<HelperResponse, HelperError> {
        let stream = tokio::net::UnixStream::connect(&self.socket)
            .await
            .map_err(unavailable)?;
        let (r, mut w) = stream.into_split();
        w.write_all(line.as_bytes()).await.map_err(unavailable)?;
        let mut reply = String::new();
        let n = BufReader::new(r)
            .read_line(&mut reply)
            .await
            .map_err(unavailable)?;
        if n == 0 {
            return Err(unavailable("connection closed"));
        }
        parse_reply(&reply, id, tool)
    }
}

#[cfg(unix)]
#[async_trait::async_trait]
impl HelperClient for SocketHelperClient {
    async fn call(&self, mut req: HelperRequest) -> Result<HelperResponse, HelperError> {
        check_args(&req.tool, &req.args)?;
        req.token = self.token.clone();
        let line = encode(&req)?;
        let exchange = self.exchange(&line, &req.id, &req.tool);
        match tokio::time::timeout(timeout_for(&req), exchange).await {
            Ok(r) => r,
            Err(_) => Err(unavailable("timed out")),
        }
    }
}

struct Running {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
}

/// Talks JSON lines to a child process; calls are serialized, a dead child
/// is respawned on the next call. The token is always empty. The child gets `--stdio`: the
/// real helper binary serves stdin and stdout only with it (socket mode otherwise).
pub struct ProcessHelperClient {
    path: PathBuf,
    env: Vec<(String, String)>,
    state: tokio::sync::Mutex<Option<Running>>,
}

impl ProcessHelperClient {
    pub fn spawn_with_env(path: &Path, env: Vec<(String, String)>) -> io::Result<Self> {
        Ok(Self {
            path: path.to_path_buf(),
            env,
            state: tokio::sync::Mutex::new(None),
        })
    }

    fn start(&self) -> Result<Running, HelperError> {
        let mut child = Command::new(&self.path)
            .arg("--stdio")
            .envs(self.env.iter().map(|(k, v)| (k, v)))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(unavailable)?;
        let stdin = child.stdin.take().ok_or_else(|| unavailable("no stdin"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| unavailable("no stdout"))?;
        Ok(Running {
            child,
            stdin,
            stdout: BufReader::new(stdout),
        })
    }
}

async fn round_trip(run: &mut Running, line: &str) -> Result<String, HelperError> {
    run.stdin
        .write_all(line.as_bytes())
        .await
        .map_err(unavailable)?;
    run.stdin.flush().await.map_err(unavailable)?;
    let mut reply = String::new();
    let n = run
        .stdout
        .read_line(&mut reply)
        .await
        .map_err(unavailable)?;
    if n == 0 {
        return Err(unavailable("helper exited"));
    }
    Ok(reply)
}

#[async_trait::async_trait]
impl HelperClient for ProcessHelperClient {
    async fn call(&self, mut req: HelperRequest) -> Result<HelperResponse, HelperError> {
        check_args(&req.tool, &req.args)?;
        req.token = String::new();
        let line = encode(&req)?;
        let mut guard = self.state.lock().await;
        if let Some(run) = guard.as_mut()
            && !matches!(run.child.try_wait(), Ok(None))
        {
            *guard = None;
        }
        // Out of the slot during the round trip: a call dropped mid-way (its request went
        // away) drops the child with it (killed on drop), so no later call reads its reply.
        let mut run = match guard.take() {
            Some(run) => run,
            None => self.start()?,
        };
        let out = tokio::time::timeout(timeout_for(&req), round_trip(&mut run, &line)).await;
        match out {
            Ok(Ok(reply)) => {
                let parsed = parse_reply(&reply, &req.id, &req.tool);
                // A reply out of turn (other id) or unreadable: the stream is out of sync, the
                // child is dropped and the next call starts a fresh one.
                if !matches!(parsed, Err(HelperError::Protocol(_))) {
                    *guard = Some(run);
                }
                parsed
            }
            Ok(Err(e)) => Err(e),
            // Out of sync after a timeout: the child is dropped.
            Err(_) => Err(unavailable("timed out")),
        }
    }
}

struct Unavailable(String);

#[async_trait::async_trait]
impl HelperClient for Unavailable {
    async fn call(&self, _req: HelperRequest) -> Result<HelperResponse, HelperError> {
        Err(HelperError::HelperUnavailable(self.0.clone()))
    }
}

/// `Some(path)` selects the process client, `None` the socket client.
pub fn helper_client_with(
    env_value: Option<String>,
    socket: PathBuf,
    token: &Path,
) -> Arc<dyn HelperClient> {
    match env_value.filter(|v| !v.is_empty()) {
        Some(path) => match ProcessHelperClient::spawn_with_env(Path::new(&path), Vec::new()) {
            Ok(c) => Arc::new(c),
            Err(e) => Arc::new(Unavailable(e.to_string())),
        },
        #[cfg(unix)]
        None => match SocketHelperClient::new(socket, token) {
            Ok(c) => Arc::new(c),
            Err(e) => {
                tracing::warn!(event = "helper_token_write_failed", error = %e);
                Arc::new(Unavailable(e.to_string()))
            }
        },
        #[cfg(not(unix))]
        None => {
            let _ = (socket, token);
            Arc::new(Unavailable(HELPER_UNSUPPORTED.into()))
        }
    }
}

/// Why every helper call fails where the Computer helper (a Mac app) cannot run.
#[cfg(not(unix))]
const HELPER_UNSUPPORTED: &str = "the Computer helper is not available on this platform";

/// Socket client on the helper files of the daemon that owns `data_dir`.
pub fn helper_client_from(env_value: Option<String>, data_dir: &Path) -> Arc<dyn HelperClient> {
    helper_client_with(env_value, socket_path(data_dir), &token_path(data_dir))
}

/// The helper named by `FONDATION_COMPUTER_HELPER`, or the socket client. Windows has no
/// helper: every call fails with `HelperUnavailable`, whatever the variable says.
pub fn helper_client_from_env(data_dir: &Path) -> Arc<dyn HelperClient> {
    #[cfg(unix)]
    {
        helper_client_from(std::env::var("FONDATION_COMPUTER_HELPER").ok(), data_dir)
    }
    #[cfg(not(unix))]
    {
        let _ = data_dir;
        Arc::new(Unavailable(HELPER_UNSUPPORTED.into()))
    }
}

fn control_request(tool: &str, args: Value) -> HelperRequest {
    control_request_in(&BotWorkspace::Session, tool, args)
}

/// A control request for `workspace`: the helper relays `status`, `inspect`, `set_banner` and
/// `reset_banners` of a VM workspace to that VM's guest helper (P4).
fn control_request_in(workspace: &BotWorkspace, tool: &str, args: Value) -> HelperRequest {
    HelperRequest {
        id: uuid::Uuid::new_v4().to_string(),
        token: String::new(),
        tool: tool.to_string(),
        args,
        workspace: workspace.clone(),
    }
}

fn decode<T: serde::de::DeserializeOwned>(resp: HelperResponse) -> Result<T, HelperError> {
    serde_json::from_value(resp.result.unwrap_or_else(|| json!({})))
        .map_err(|e| HelperError::Protocol(format!("bad result: {e}")))
}

pub async fn status(client: &dyn HelperClient) -> Result<HelperStatus, HelperError> {
    decode(
        client
            .call(control_request(CONTROL_STATUS, json!({})))
            .await?,
    )
}

/// The status of `workspace`: for a VM, the guest helper's status with the host's stop state
/// laid over it (`resumeRequested` always false).
pub async fn status_in(
    client: &dyn HelperClient,
    workspace: &BotWorkspace,
) -> Result<HelperStatus, HelperError> {
    decode(
        client
            .call(control_request_in(workspace, CONTROL_STATUS, json!({})))
            .await?,
    )
}

/// Asks the helper about the element a tool call targets, without acting.
pub async fn inspect(
    client: &dyn HelperClient,
    tool: &str,
    args: &Value,
) -> Result<InspectResult, HelperError> {
    inspect_in(client, &BotWorkspace::Session, tool, args).await
}

/// [`inspect`] in `workspace` (a VM's guest describes its own screen).
pub async fn inspect_in(
    client: &dyn HelperClient,
    workspace: &BotWorkspace,
    tool: &str,
    args: &Value,
) -> Result<InspectResult, HelperError> {
    let body = json!({ "tool": tool, "args": args });
    decode(
        client
            .call(control_request_in(workspace, CONTROL_INSPECT, body))
            .await?,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    fn fresh(dir: &Path) -> io::Result<SocketHelperClient> {
        SocketHelperClient::new(dir.join("computer.sock"), &dir.join("computer.token"))
    }

    /// I2: a VM tool call outwaits the host helper's 120 s wait for the guest; control
    /// requests keep the short timeout, session tools and `vm_*` requests the 60 s one.
    #[test]
    fn vm_tool_calls_outwait_the_guest_link() {
        let req = |tool: &str, workspace: BotWorkspace| HelperRequest {
            workspace,
            ..control_request(tool, json!({}))
        };
        let vm = || BotWorkspace::Vm {
            vm_id: "vm_1".into(),
        };
        assert_eq!(timeout_for(&req("click", vm())), Duration::from_secs(130));
        assert!(timeout_for(&req("click", vm())) > Duration::from_secs(120));
        assert_eq!(
            timeout_for(&req("click", BotWorkspace::Session)),
            TOOL_TIMEOUT
        );
        assert_eq!(timeout_for(&req("status", vm())), SHORT_TIMEOUT);
        assert_eq!(
            timeout_for(&req("vm_stop", BotWorkspace::Session)),
            TOOL_TIMEOUT
        );
    }

    #[cfg(unix)]
    #[test]
    fn writes_a_fresh_token_file_0600() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("computer.token");
        std::fs::write(&path, "a much longer previous content than any token").unwrap();
        let c = fresh(tmp.path()).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), c.token);
        assert_eq!(c.token.len(), 64);
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    #[cfg(unix)]
    #[test]
    fn refuses_a_symlinked_token_and_leaves_the_target_alone() {
        let real = tempfile::tempdir().unwrap();
        let target = real.path().join("computer.token");
        std::fs::write(&target, "real-daemon-token").unwrap();
        let other = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(&target, other.path().join("computer.token")).unwrap();
        assert!(fresh(other.path()).is_err());
        assert_eq!(
            std::fs::read_to_string(&target).unwrap(),
            "real-daemon-token"
        );
    }

    #[cfg(unix)]
    #[test]
    fn refuses_a_hard_linked_token_and_leaves_the_other_name_alone() {
        let tmp = tempfile::tempdir().unwrap();
        let real = tmp.path().join("real");
        let other = tmp.path().join("other");
        std::fs::create_dir_all(&real).unwrap();
        std::fs::create_dir_all(&other).unwrap();
        let target = real.join("computer.token");
        std::fs::write(&target, "real-daemon-token").unwrap();
        std::fs::hard_link(&target, other.join("computer.token")).unwrap();
        assert!(fresh(&other).is_err());
        assert_eq!(
            std::fs::read_to_string(&target).unwrap(),
            "real-daemon-token"
        );
    }

    #[cfg(unix)]
    #[test]
    fn refuses_a_token_path_that_is_a_directory() {
        let tmp = tempfile::tempdir().unwrap();
        std::fs::create_dir(tmp.path().join("computer.token")).unwrap();
        assert!(fresh(tmp.path()).is_err());
    }
}
