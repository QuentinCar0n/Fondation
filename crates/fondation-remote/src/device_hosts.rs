//! Device hosts configured in Settings > Devices, listed in the Device panel next to this Mac.
//!
//! Two KV keys describe them:
//! - `deviceHosts` (written by Settings > Devices > Device hosts): Simlock gateways
//!   `{id, kind: "simlock", label, origin, agentToken, enabled}` and Expo accounts
//!   `{id, kind: "expo", label, expoToken, enabled}`;
//! - `devices.sources` (written by the Mac from Settings > Devices > Device sources): SSH hosts
//!   `[{source: "ssh://[user@]host[:port]", identity: "~/.ssh/id_ed25519"}]`.
//!
//! `GET /api/devices/hosts` answers `{"hosts": [...]}`, one entry per enabled host:
//! `{id, kind, label, status: "ready" | "unreachable", message, devices: [DeviceInfo]}`.
//! - An SSH host runs `xcrun simctl list devices available -j` over a non-interactive `ssh`
//!   (BatchMode, 8 s connect timeout) and lists the simulators it answers with.
//! - A Simlock gateway or an Expo account leases its devices when an agent opens one: the panel
//!   shows whether it answers and accepts its token, without a device list.
//! - A host that does not answer is `unreachable` with one short sentence, never a raw dump.
//!
//! Answers are kept [`CACHE_FOR`] per configuration: the panel asks every few seconds and an SSH
//! round trip costs a second or more.

use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use axum::extract::State;
use axum::routing::get;
use axum::{Json, Router};
use fondation_protocol::DeviceInfo;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::FondationRuntime;

pub const HOSTS_KEY: &str = "deviceHosts";
pub const SOURCES_KEY: &str = "devices.sources";
pub const CACHE_FOR: Duration = Duration::from_secs(20);
const SSH_LIMIT: Duration = Duration::from_secs(15);
const HTTP_LIMIT: Duration = Duration::from_secs(6);

/// One configured host, as the panel needs it (tokens stay on this side).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum HostConfig {
    Ssh {
        source: String,
        target: SshTarget,
        identity: Option<String>,
    },
    Simlock {
        id: String,
        label: String,
        origin: String,
        token: String,
    },
    Expo {
        id: String,
        label: String,
        token: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SshTarget {
    pub host: String,
    pub user: Option<String>,
    pub port: Option<u16>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct HostEntry {
    pub id: String,
    pub kind: String,
    pub label: String,
    pub status: String,
    pub message: Option<String>,
    pub devices: Vec<DeviceInfo>,
}

/// `ssh://[user@]host[:port]`, nothing else (no path, no query).
pub fn parse_ssh_source(s: &str) -> Option<SshTarget> {
    let rest = s.trim().strip_prefix("ssh://")?;
    let rest = rest.trim_end_matches('/');
    if rest.is_empty()
        || rest.contains('/')
        || rest.contains('?')
        || rest.contains(char::is_whitespace)
    {
        return None;
    }
    let (user, hostport) = match rest.rsplit_once('@') {
        Some((u, h)) if !u.is_empty() => (Some(u.to_string()), h),
        Some(_) => return None,
        None => (None, rest),
    };
    let (host, port) = match hostport.rsplit_once(':') {
        Some((h, p)) => (h, Some(p.parse::<u16>().ok()?)),
        None => (hostport, None),
    };
    if host.is_empty() || host.starts_with('-') {
        return None;
    }
    Some(SshTarget {
        host: host.to_string(),
        user,
        port,
    })
}

/// The hosts to list: enabled Simlock and Expo entries of `deviceHosts`, then the SSH sources.
pub fn configured_hosts(hosts: Option<&Value>, sources: Option<&Value>) -> Vec<HostConfig> {
    let mut out = Vec::new();
    for h in hosts.and_then(Value::as_array).into_iter().flatten() {
        let s = |k: &str| {
            h.get(k)
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string()
        };
        if h.get("enabled").and_then(Value::as_bool) == Some(false) {
            continue;
        }
        let id = s("id");
        match s("kind").as_str() {
            "simlock" if !s("origin").is_empty() => out.push(HostConfig::Simlock {
                id,
                label: if s("label").is_empty() {
                    s("origin")
                } else {
                    s("label")
                },
                origin: s("origin").trim_end_matches('/').to_string(),
                token: s("agentToken"),
            }),
            "expo" => out.push(HostConfig::Expo {
                id,
                label: if s("label").is_empty() {
                    "Expo".into()
                } else {
                    s("label")
                },
                token: s("expoToken"),
            }),
            _ => {}
        }
    }
    for src in sources.and_then(Value::as_array).into_iter().flatten() {
        // Plain strings (older Macs) or {source, identity}.
        let (source, identity) = match src {
            Value::String(s) => (s.clone(), None),
            o => (
                o.get("source")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                o.get("identity")
                    .and_then(Value::as_str)
                    .filter(|i| !i.trim().is_empty())
                    .map(str::to_string),
            ),
        };
        if let Some(target) = parse_ssh_source(&source) {
            out.push(HostConfig::Ssh {
                source,
                target,
                identity,
            });
        }
    }
    out
}

fn expand_home(p: &str) -> String {
    match (
        fondation_platform::paths::strip_home_prefix(p),
        std::env::var("HOME"),
    ) {
        // Windows joins as a path (`C:\Users\q\.ssh\id`); Unix keeps the text as always.
        (Some(rest), Ok(home)) if cfg!(windows) => {
            std::path::Path::new(&home).join(rest).display().to_string()
        }
        (Some(rest), Ok(home)) => format!("{home}/{rest}"),
        _ => p.to_string(),
    }
}

/// Arguments of the `ssh` call that lists an SSH host's simulators. The host and the identity
/// stay single arguments (no shell on this side); the remote command is fixed.
pub fn ssh_list_args(t: &SshTarget, identity: Option<&str>) -> Vec<String> {
    let mut a: Vec<String> = [
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=8",
        "-o",
        "StrictHostKeyChecking=accept-new",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    if let Some(i) = identity {
        a.extend([
            "-i".to_string(),
            expand_home(i),
            "-o".into(),
            "IdentitiesOnly=yes".into(),
        ]);
    }
    if let Some(p) = t.port {
        a.extend(["-p".to_string(), p.to_string()]);
    }
    a.push(match &t.user {
        Some(u) => format!("{u}@{}", t.host),
        None => t.host.clone(),
    });
    a.extend([
        "--".to_string(),
        "xcrun simctl list devices available -j".to_string(),
    ]);
    a
}

/// One sentence for a failed SSH listing (stderr of `ssh` or of the remote `xcrun`).
pub fn readable_ssh_error(host: &str, stderr: &str) -> String {
    let e = stderr.to_lowercase();
    if e.contains("permission denied") || e.contains("no supported authentication") {
        return format!(
            "{host} refused the SSH key. Choose its identity file in Settings > Devices."
        );
    }
    if e.contains("could not resolve hostname") || e.contains("nodename nor servname") {
        return format!("{host} is not a known host name.");
    }
    if e.contains("timed out")
        || e.contains("connection refused")
        || e.contains("no route to host")
        || e.contains("network is unreachable")
        || e.contains("host is down")
    {
        return format!("{host} did not answer over SSH.");
    }
    if e.contains("host key verification failed")
        || e.contains("remote host identification has changed")
    {
        return format!("{host}'s SSH host key changed. Check it before connecting again.");
    }
    if e.contains("xcrun") || e.contains("simctl") || e.contains("command not found") {
        return format!("{host} has no Xcode simulators (xcrun simctl is missing).");
    }
    format!("{host} could not list its simulators over SSH.")
}

/// Runs a command with a wall-clock limit; `Err` holds stderr (or why it could not run).
fn run_limited(mut cmd: Command, limit: Duration) -> Result<Vec<u8>, String> {
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| e.to_string())?;
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if started.elapsed() >= limit => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("connection timed out".into());
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(e) => return Err(e.to_string()),
        }
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    if out.status.success() {
        Ok(out.stdout)
    } else {
        Err(String::from_utf8_lossy(&out.stderr).into_owned())
    }
}

/// How a host is probed. The daemon uses [`LiveProber`]; tests give canned answers.
pub trait HostProber: Send + Sync {
    /// stdout of `ssh <args>`, or its stderr.
    fn ssh(&self, args: &[String]) -> Result<Vec<u8>, String>;
    /// HTTP status of `GET origin` with the agent token, or why there was none.
    fn simlock(&self, origin: &str, token: &str) -> Result<u16, String>;
    /// HTTP status and body of Expo's GraphQL `meActor` with the token.
    fn expo(&self, token: &str) -> Result<(u16, String), String>;
}

pub struct LiveProber;

/// Runs one request on a small runtime of its own (probes run on plain threads).
fn block_on<T>(f: impl std::future::Future<Output = Result<T, String>>) -> Result<T, String> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?
        .block_on(f)
}

fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(HTTP_LIMIT)
        .build()
        .unwrap_or_else(|_| reqwest::Client::new())
}

impl HostProber for LiveProber {
    fn ssh(&self, args: &[String]) -> Result<Vec<u8>, String> {
        let mut c = Command::new("ssh");
        c.args(args);
        run_limited(c, SSH_LIMIT)
    }
    fn simlock(&self, origin: &str, token: &str) -> Result<u16, String> {
        let (origin, token) = (origin.to_string(), token.to_string());
        block_on(async move {
            let mut r = http().get(&origin);
            if !token.is_empty() {
                r = r.bearer_auth(&token);
            }
            r.send()
                .await
                .map(|r| r.status().as_u16())
                .map_err(|e| e.to_string())
        })
    }
    fn expo(&self, token: &str) -> Result<(u16, String), String> {
        let token = token.to_string();
        block_on(async move {
            let r = http()
                .post("https://api.expo.dev/graphql")
                .bearer_auth(&token)
                .json(&json!({ "query": "{ meActor { __typename } }" }))
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let code = r.status().as_u16();
            Ok((code, r.text().await.unwrap_or_default()))
        })
    }
}

fn entry(
    id: String,
    kind: &str,
    label: String,
    result: Result<(Option<String>, Vec<DeviceInfo>), String>,
) -> HostEntry {
    match result {
        Ok((message, devices)) => HostEntry {
            id,
            kind: kind.into(),
            label,
            status: "ready".into(),
            message,
            devices,
        },
        Err(message) => HostEntry {
            id,
            kind: kind.into(),
            label,
            status: "unreachable".into(),
            message: Some(message),
            devices: Vec::new(),
        },
    }
}

/// Probes one host.
pub fn probe(h: &HostConfig, p: &dyn HostProber) -> HostEntry {
    match h {
        HostConfig::Ssh {
            source,
            target,
            identity,
        } => {
            let r = p
                .ssh(&ssh_list_args(target, identity.as_deref()))
                .map_err(|e| readable_ssh_error(&target.host, &e))
                .and_then(|out| {
                    crate::devices::parse_device_list(&out).map_err(|_| {
                        format!("{} answered, but not with a simulator list.", target.host)
                    })
                })
                .map(|d| {
                    let msg = d
                        .is_empty()
                        .then(|| format!("No simulators on {}.", target.host));
                    (msg, d)
                });
            entry(source.clone(), "ssh", target.host.clone(), r)
        }
        HostConfig::Simlock {
            id,
            label,
            origin,
            token,
        } => {
            let r = match p.simlock(origin, token) {
                Ok(401 | 403) => Err("The gateway refused the agent token.".to_string()),
                Ok(c) if c >= 500 => Err(format!("The gateway answered with an error ({c}).")),
                Ok(_) => Ok((
                    Some("Devices are leased when an agent opens one.".to_string()),
                    Vec::new(),
                )),
                Err(_) => Err("The gateway did not answer.".to_string()),
            };
            entry(id.clone(), "simlock", label.clone(), r)
        }
        HostConfig::Expo { id, label, token } => {
            let r = if token.is_empty() {
                Err("Add an Expo access token in Settings > Devices.".to_string())
            } else {
                match p.expo(token) {
                    Ok((200, body)) if body.contains("meActor") && !body.contains("\"errors\"") => {
                        Ok((
                            Some("Expo devices start when an agent opens one.".to_string()),
                            Vec::new(),
                        ))
                    }
                    Ok((code, _)) if code < 500 => {
                        Err("Expo refused the access token.".to_string())
                    }
                    Ok((code, _)) => Err(format!("Expo answered with an error ({code}).")),
                    Err(_) => Err("Expo did not answer.".to_string()),
                }
            };
            entry(id.clone(), "expo", label.clone(), r)
        }
    }
}

/// Probes every host, in parallel (one slow SSH host never holds the others).
pub fn probe_all(hosts: &[HostConfig], p: Arc<dyn HostProber>) -> Vec<HostEntry> {
    std::thread::scope(|s| {
        let handles: Vec<_> = hosts
            .iter()
            .map(|h| {
                let p = Arc::clone(&p);
                s.spawn(move || probe(h, p.as_ref()))
            })
            .collect();
        handles.into_iter().filter_map(|h| h.join().ok()).collect()
    })
}

type Cache = Mutex<Option<(Instant, Vec<HostConfig>, Vec<HostEntry>)>>;

fn cache() -> &'static Cache {
    static C: OnceLock<Cache> = OnceLock::new();
    C.get_or_init(Default::default)
}

/// The panel's list: cached [`CACHE_FOR`] while the configuration stays the same.
pub fn list_hosts(config: Vec<HostConfig>, p: Arc<dyn HostProber>, now: Instant) -> Vec<HostEntry> {
    if config.is_empty() {
        return Vec::new();
    }
    if let Some((at, cfg, entries)) = cache()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .as_ref()
        && *cfg == config
        && now.duration_since(*at) < CACHE_FOR
    {
        return entries.clone();
    }
    let entries = probe_all(&config, p);
    *cache().lock().unwrap_or_else(PoisonError::into_inner) = Some((now, config, entries.clone()));
    entries
}

#[derive(Deserialize)]
struct Refresh {
    #[serde(default)]
    refresh: Option<String>,
}

async fn api_hosts(
    State(rt): State<Arc<FondationRuntime>>,
    axum::extract::Query(q): axum::extract::Query<Refresh>,
) -> Json<Value> {
    let hosts = rt.store.get_kv(HOSTS_KEY).ok().flatten();
    let sources = rt.store.get_kv(SOURCES_KEY).ok().flatten();
    let config = configured_hosts(hosts.as_ref(), sources.as_ref());
    if q.refresh.is_some() {
        *cache().lock().unwrap_or_else(PoisonError::into_inner) = None;
    }
    let list = tokio::task::spawn_blocking(move || {
        list_hosts(config, Arc::new(LiveProber), Instant::now())
    })
    .await
    .unwrap_or_default();
    Json(json!({ "hosts": list }))
}

pub fn device_hosts_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/devices/hosts", get(api_hosts))
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Canned {
        ssh: Result<Vec<u8>, String>,
        simlock: Result<u16, String>,
        expo: Result<(u16, String), String>,
    }

    impl HostProber for Canned {
        fn ssh(&self, _: &[String]) -> Result<Vec<u8>, String> {
            self.ssh.clone()
        }
        fn simlock(&self, _: &str, _: &str) -> Result<u16, String> {
            self.simlock.clone()
        }
        fn expo(&self, _: &str) -> Result<(u16, String), String> {
            self.expo.clone()
        }
    }

    fn ok() -> Canned {
        Canned {
            ssh: Ok(br#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"udid":"A","name":"iPhone","state":"Booted","isAvailable":true}]}}"#.to_vec()),
            simlock: Ok(200),
            expo: Ok((200, r#"{"data":{"meActor":{"__typename":"User"}}}"#.into())),
        }
    }

    fn down() -> Canned {
        Canned {
            ssh: Err("ssh: connect to host mini.local port 22: Operation timed out".into()),
            simlock: Err("error sending request".into()),
            expo: Ok((401, r#"{"errors":[{"message":"Unauthorized"}]}"#.into())),
        }
    }

    #[test]
    fn parses_ssh_sources() {
        assert_eq!(
            parse_ssh_source("ssh://ci@mini.local:2222"),
            Some(SshTarget {
                host: "mini.local".into(),
                user: Some("ci".into()),
                port: Some(2222)
            })
        );
        assert_eq!(
            parse_ssh_source("ssh://mini"),
            Some(SshTarget {
                host: "mini".into(),
                user: None,
                port: None
            })
        );
        assert_eq!(parse_ssh_source("ssh://-oProxyCommand=x"), None);
        assert_eq!(parse_ssh_source("ssh://host/path"), None);
        assert_eq!(parse_ssh_source("ssh://host:abc"), None);
        assert_eq!(parse_ssh_source("https://host"), None);
        assert_eq!(parse_ssh_source("ssh://"), None);
    }

    #[test]
    fn ssh_args_keep_host_and_identity_as_single_arguments() {
        let t = SshTarget {
            host: "mini.local".into(),
            user: Some("ci".into()),
            port: Some(2222),
        };
        let a = ssh_list_args(&t, Some("/keys/my key"));
        assert!(a.windows(2).any(|w| w == ["-i", "/keys/my key"]));
        assert!(a.windows(2).any(|w| w == ["-p", "2222"]));
        assert!(a.contains(&"BatchMode=yes".to_string()));
        let at = a.iter().position(|x| x == "ci@mini.local").unwrap();
        assert_eq!(
            &a[at + 1..],
            ["--", "xcrun simctl list devices available -j"]
        );
    }

    #[test]
    fn reads_configuration_and_skips_disabled_or_invalid_hosts() {
        let hosts = json!([
            {"id": "s1", "kind": "simlock", "label": "", "origin": "https://gw.example:4700/", "agentToken": "t", "enabled": true},
            {"id": "s2", "kind": "simlock", "origin": "https://off.example", "enabled": false},
            {"id": "e1", "kind": "expo", "label": "Team", "expoToken": "x"},
            {"id": "z", "kind": "other"}
        ]);
        let sources = json!(["ssh://mini", {"source": "ssh://ci@lab:22", "identity": "~/.ssh/lab"}, "nonsense"]);
        let c = configured_hosts(Some(&hosts), Some(&sources));
        assert_eq!(c.len(), 4);
        assert!(
            matches!(&c[0], HostConfig::Simlock { label, origin, .. } if label == "https://gw.example:4700/" && origin == "https://gw.example:4700")
        );
        assert!(matches!(&c[1], HostConfig::Expo { label, .. } if label == "Team"));
        assert!(matches!(&c[2], HostConfig::Ssh { identity: None, .. }));
        assert!(matches!(&c[3], HostConfig::Ssh { identity: Some(i), .. } if i == "~/.ssh/lab"));
        assert!(configured_hosts(None, Some(&json!("bad"))).is_empty());
    }

    #[test]
    fn reachable_hosts_are_ready() {
        let c = configured_hosts(
            Some(
                &json!([{"id": "s", "kind": "simlock", "origin": "https://gw"}, {"id": "e", "kind": "expo", "expoToken": "x"}]),
            ),
            Some(&json!(["ssh://mini"])),
        );
        let out = probe_all(&c, Arc::new(ok()));
        assert!(out.iter().all(|e| e.status == "ready"), "{out:?}");
        let ssh = out.iter().find(|e| e.kind == "ssh").unwrap();
        assert_eq!(ssh.devices.len(), 1);
        assert_eq!(ssh.devices[0].name, "iPhone");
        assert_eq!(ssh.message, None);
        assert_eq!(ssh.label, "mini");
    }

    #[test]
    fn unreachable_hosts_say_so_in_one_sentence() {
        let c = configured_hosts(
            Some(
                &json!([{"id": "s", "kind": "simlock", "origin": "https://gw"}, {"id": "e", "kind": "expo", "expoToken": "x"}]),
            ),
            Some(&json!(["ssh://mini.local"])),
        );
        let out = probe_all(&c, Arc::new(down()));
        assert!(
            out.iter()
                .all(|e| e.status == "unreachable" && e.devices.is_empty()),
            "{out:?}"
        );
        let msg = |k: &str| {
            out.iter()
                .find(|e| e.kind == k)
                .unwrap()
                .message
                .clone()
                .unwrap()
        };
        assert_eq!(msg("ssh"), "mini.local did not answer over SSH.");
        assert_eq!(msg("simlock"), "The gateway did not answer.");
        assert_eq!(msg("expo"), "Expo refused the access token.");
    }

    #[test]
    fn simlock_token_refused_and_expo_without_token() {
        let p = Canned {
            simlock: Ok(403),
            ..ok()
        };
        let s = probe(
            &HostConfig::Simlock {
                id: "s".into(),
                label: "gw".into(),
                origin: "https://gw".into(),
                token: "t".into(),
            },
            &p,
        );
        assert_eq!(
            s.message.as_deref(),
            Some("The gateway refused the agent token.")
        );
        let e = probe(
            &HostConfig::Expo {
                id: "e".into(),
                label: "Expo".into(),
                token: String::new(),
            },
            &p,
        );
        assert_eq!(e.status, "unreachable");
    }

    #[test]
    fn ssh_errors_are_readable() {
        assert!(
            readable_ssh_error("m", "ci@m: Permission denied (publickey).")
                .contains("refused the SSH key")
        );
        assert_eq!(
            readable_ssh_error(
                "m",
                "ssh: Could not resolve hostname m: nodename nor servname provided"
            ),
            "m is not a known host name."
        );
        assert!(
            readable_ssh_error("m", "bash: xcrun: command not found")
                .contains("xcrun simctl is missing")
        );
        assert_eq!(
            readable_ssh_error("m", "weird"),
            "m could not list its simulators over SSH."
        );
        let p = Canned {
            ssh: Ok(b"not json".to_vec()),
            ..ok()
        };
        let t = SshTarget {
            host: "m".into(),
            user: None,
            port: None,
        };
        let e = probe(
            &HostConfig::Ssh {
                source: "ssh://m".into(),
                target: t,
                identity: None,
            },
            &p,
        );
        assert_eq!(
            e.message.as_deref(),
            Some("m answered, but not with a simulator list.")
        );
    }

    #[test]
    fn answers_are_cached_per_configuration() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        struct Counting(AtomicUsize);
        impl HostProber for Counting {
            fn ssh(&self, _: &[String]) -> Result<Vec<u8>, String> {
                self.0.fetch_add(1, Ordering::SeqCst);
                Ok(br#"{"devices":{}}"#.to_vec())
            }
            fn simlock(&self, _: &str, _: &str) -> Result<u16, String> {
                Ok(200)
            }
            fn expo(&self, _: &str) -> Result<(u16, String), String> {
                Ok((200, String::new()))
            }
        }
        let p = Arc::new(Counting(AtomicUsize::new(0)));
        let cfg = configured_hosts(None, Some(&json!(["ssh://cache-test-host"])));
        let t0 = Instant::now();
        let first = list_hosts(cfg.clone(), p.clone(), t0);
        assert_eq!(
            first[0].message.as_deref(),
            Some("No simulators on cache-test-host.")
        );
        list_hosts(cfg.clone(), p.clone(), t0 + Duration::from_secs(5));
        assert_eq!(p.0.load(Ordering::SeqCst), 1);
        list_hosts(cfg, p.clone(), t0 + CACHE_FOR + Duration::from_secs(1));
        assert_eq!(p.0.load(Ordering::SeqCst), 2);
        assert!(list_hosts(Vec::new(), p, t0).is_empty());
    }
}
