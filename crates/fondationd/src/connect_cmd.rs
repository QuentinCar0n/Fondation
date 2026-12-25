//! `fondationd connect link|status|unlink`.
//!
//! The commands talk to the running daemon on its loopback API (`/api/cloud/*`, which the
//! relay never exposes), with its API token (SEC1): the one in the data directory whose
//! `daemon.json` names the port. `link` prints a code to type in Fondation on an approved Mac or
//! iPhone (Settings > Fondation Connect > Link a machine), then waits for the approval.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// Production Fondation Connect service.
pub const DEFAULT_ACCOUNT_URL: &str =
    "https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io";

pub enum Action {
    Status {
        json: bool,
    },
    Link {
        account_url: String,
        root: Option<String>,
        no_wait: bool,
    },
    Unlink {
        local: bool,
    },
}

pub struct Args {
    pub port: Option<u16>,
    /// `--data-dir` of the CLI, when given.
    pub data_dir: Option<PathBuf>,
    pub action: Action,
}

/// A client that sends `token` (the API token of the daemon it talks to).
fn client(token: Option<&str>) -> reqwest::Client {
    let mut headers = reqwest::header::HeaderMap::new();
    if let Some(v) = token.and_then(|t| format!("Bearer {t}").parse().ok()) {
        headers.insert(reqwest::header::AUTHORIZATION, v);
    }
    reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .default_headers(headers)
        .build()
        .expect("http client")
}

/// Data directories a local daemon may use: `--data-dir`, fondationd's default, the app's.
fn candidate_dirs(explicit: Option<&Path>) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = explicit.map(Path::to_path_buf).into_iter().collect();
    if let Some(home) = dirs::home_dir() {
        dirs.push(home.join(".fondation/userdata"));
        dirs.push(home.join("Library/Application Support/Fondation"));
    }
    dirs
}

fn read_token(dir: &Path) -> Option<String> {
    let t = std::fs::read_to_string(dir.join(fondation_remote::local_guard::TOKEN_FILE)).ok()?;
    let t = t.trim();
    (!t.is_empty()).then(|| t.to_string())
}

/// API token of the daemon on `port`: the data directory whose `daemon.json` names that port,
/// else `--data-dir`.
fn token_for_port(port: u16, dirs: &[PathBuf], explicit: Option<&Path>) -> Option<String> {
    dirs.iter()
        .find(|d| crate::cli_daemon::sidecar_port(d) == Some(port))
        .and_then(|d| read_token(d))
        .or_else(|| explicit.and_then(read_token))
}

/// The daemon to talk to and a client with its token: `--port`, else `FONDATION_PORT`, else
/// the ports named by the data directories' `daemon.json`, then 7433 (CLI daemon) and 50338.
async fn find_daemon(
    port: Option<u16>,
    data_dir: Option<&Path>,
) -> Result<(String, reqwest::Client), String> {
    let dirs = candidate_dirs(data_dir);
    let candidates: Vec<u16> = match port.or_else(|| {
        std::env::var("FONDATION_PORT")
            .ok()
            .and_then(|p| p.parse().ok())
    }) {
        Some(p) => vec![p],
        None => {
            let mut ports: Vec<u16> = dirs
                .iter()
                .filter_map(|d| crate::cli_daemon::sidecar_port(d))
                .collect();
            for p in [7433, 50338] {
                if !ports.contains(&p) {
                    ports.push(p);
                }
            }
            ports
        }
    };
    let mut refused = None;
    for p in &candidates {
        let base = format!("http://127.0.0.1:{p}");
        let http = client(token_for_port(*p, &dirs, data_dir).as_deref());
        match http
            .get(format!("{base}/api/cloud/status"))
            .timeout(Duration::from_secs(3))
            .send()
            .await
        {
            Ok(r) if r.status().is_success() => return Ok((base, http)),
            Ok(r) if r.status() == reqwest::StatusCode::UNAUTHORIZED => refused = Some(*p),
            _ => {}
        }
    }
    if let Some(p) = refused {
        return Err(format!(
            "The Fondation daemon on 127.0.0.1:{p} needs its API token. Pass --data-dir with that daemon's data directory."
        ));
    }
    let ports: Vec<String> = candidates.iter().map(|p| p.to_string()).collect();
    Err(format!(
        "No Fondation daemon answers on 127.0.0.1:{}. Start Fondation (or `fondationd up`), or pass --port.",
        ports.join(" or :")
    ))
}

async fn status(http: &reqwest::Client, base: &str) -> Result<Value, String> {
    let r = http
        .get(format!("{base}/api/cloud/status"))
        .send()
        .await
        .map_err(|e| format!("Could not read Fondation Connect link state: {e}"))?;
    r.json()
        .await
        .map_err(|e| format!("Could not read Fondation Connect link state: {e}"))
}

fn ago(ms: Option<i64>) -> String {
    let Some(ms) = ms else {
        return "never".into();
    };
    let now = chrono::Utc::now().timestamp_millis();
    let s = ((now - ms) / 1000).max(0);
    let rel = match s {
        0..=59 => format!("{s} s ago"),
        60..=3599 => format!("{} min ago", s / 60),
        3600..=86_399 => format!("{} h ago", s / 3600),
        _ => format!("{} d ago", s / 86_400),
    };
    let at = chrono::DateTime::from_timestamp_millis(ms)
        .map(|d| {
            d.with_timezone(&chrono::Local)
                .format("%Y-%m-%d %H:%M")
                .to_string()
        })
        .unwrap_or_default();
    format!("{rel} ({at})")
}

/// One-line diagnosis with the next step.
pub fn diagnosis(v: &Value) -> String {
    let status = v["status"].as_str().unwrap_or("unlinked");
    let enabled = v["enabled"].as_bool().unwrap_or(false);
    let relay = v["relay"].as_str().unwrap_or("disabled");
    match status {
        "unlinked" => "Not linked. Run `fondationd connect link` to make this environment available through Fondation Connect.".into(),
        "pending" => format!(
            "Waiting for approval{}. Type the code in Fondation on your Mac or iPhone: Settings > Fondation Connect > Link a machine.",
            v["code_v2"].as_str().map(|c| format!(" with code {c}")).unwrap_or_default()
        ),
        "revoked" => "It's no longer on your Fondation Connect account. Run `fondationd connect link` to add it again.".into(),
        "rejected" => "The request to join was rejected. Run `fondationd connect link` to try again.".into(),
        _ if !enabled => "Fondation Connect is off for this environment, so other devices cannot connect. It stays on your Fondation Connect account and keeps its host space. Turn it on in Settings > Fondation Connect, or run `fondationd connect unlink` to free the space.".into(),
        _ if relay == "online" => "Fondation Connect is on. Your approved devices can reach this environment.".into(),
        _ => format!(
            "Fondation Connect is on, but other devices cannot reach this environment (relay {relay}){}",
            v["last_error"].as_str().map(|e| format!(": {e}")).unwrap_or_else(|| ".".into())
        ),
    }
}

/// What `connect link` prints for the daemon's answer: the 13-character code of its keys.
fn link_text(v: &Value) -> Result<String, String> {
    let code = v["code_v2"].as_str().ok_or(
        "The running Fondation daemon is older than this command. Restart Fondation, then run `fondationd connect link` again.",
    )?;
    let name = v["name"].as_str().unwrap_or("this machine");
    Ok(format!(
        "Link {name} to your Fondation Connect account.\n\
         \n    {code}\n\n\
         On a Mac or iPhone already signed in to Fondation Connect, open\n\
         Settings > Fondation Connect > Link a machine, and type this code.\n\
         It expires in 10 minutes.\n\
         If the app asks for a shorter code, update Fondation there first."
    ))
}

fn print_status(v: &Value) {
    let s = |k: &str| v[k].as_str().unwrap_or("").to_string();
    println!("Fondation Connect");
    println!("  Machine        : {} ({})", s("name"), s("host_id"));
    println!("  Link           : {}", s("status"));
    println!(
        "  Relay          : {}{}",
        s("relay"),
        if v["enabled"].as_bool() == Some(true) {
            ""
        } else {
            " (turned off)"
        }
    );
    if !s("account_url").is_empty() {
        println!("  Service        : {}", s("account_url"));
    }
    if let Some(fpr) = v["root_fingerprint"].as_str() {
        println!("  Account root   : {fpr}");
    }
    let link = &v["link"];
    if let Some(ms) = link["online_since_ms"].as_i64() {
        println!("  Online since   : {}", ago(Some(ms)));
    } else if let Some(ms) = link["last_drop_ms"].as_i64() {
        println!(
            "  Last drop      : {} ({})",
            ago(Some(ms)),
            link["last_drop_reason"].as_str().unwrap_or("unknown")
        );
    }
    let linked = v["status"] == "linked";
    let none = Value::Null;
    let acct = if linked { &v["account"] } else { &none };
    println!(
        "  Last contact   : {}",
        ago(v["account"]["last_contact_ms"].as_i64())
    );
    if let (Some(used), Some(limit)) = (acct["hosts_used"].as_i64(), acct["host_limit"].as_i64()) {
        println!("  Host spaces    : {used} of {limit} used");
    }
    let direct = &v["direct"];
    let lan = if !linked {
        "closed (not linked)".to_string()
    } else if v["direct_enabled"].as_bool() == Some(false) {
        "off".to_string()
    } else if direct.is_null() || direct["port"].as_u64().unwrap_or(0) == 0 {
        "on (listens once linked and the relay is on)".to_string()
    } else {
        format!(
            "on{}",
            direct["port"]
                .as_u64()
                .map(|p| format!(", port {p}"))
                .unwrap_or_default()
        )
    };
    println!("  LAN direct     : {lan}");
    let devices = v["devices"].as_array().cloned().unwrap_or_default();
    let connected = v["connected"].as_array().cloned().unwrap_or_default();
    let sessions = v["sessions"].as_array().cloned().unwrap_or_default();
    println!(
        "  Devices        : {} on the account, {} connected now",
        devices.len(),
        connected.len()
    );
    for d in &devices {
        let id = d["id"].as_str().unwrap_or("");
        let live = connected
            .iter()
            .any(|c| c["device_id"].as_str() == Some(id))
            || sessions.iter().any(|x| {
                x["device_id"].as_str() == Some(id) && x["attached"].as_bool() == Some(true)
            });
        println!(
            "    - {:<24} {:<8} {}{}{}",
            d["name"].as_str().unwrap_or("Device"),
            d["platform"].as_str().unwrap_or(""),
            d["status"].as_str().unwrap_or(""),
            if d["verified"].as_bool() == Some(true) {
                ""
            } else {
                ", certificate does not verify"
            },
            if live { ", connected" } else { "" }
        );
    }
    let w = &v["webhooks"];
    if let Some(base) = w["relay_base"].as_str().filter(|_| linked) {
        println!("  Webhooks       : {base}/<task token>");
        println!(
            "                   {} held on the relay, {} delivered, last {}",
            acct["webhooks_queued"].as_i64().unwrap_or(0),
            w["delivered"].as_u64().unwrap_or(0),
            ago(w["last_delivered_ms"].as_i64())
        );
        println!(
            "                   Fondation Connect keeps webhook requests for up to 24 hours while this environment is offline."
        );
    }
    match acct["push_configured"].as_bool() {
        Some(false) => println!(
            "  Mobile push    : off on the service (no APNs key); apps notify locally while connected"
        ),
        Some(true) => println!(
            "  Mobile push    : on; phones registered with this environment get alerts while no app is in use"
        ),
        None => {}
    }
    println!();
    println!("{}", diagnosis(v));
}

pub async fn run(args: Args) -> i32 {
    let (base, http) = match find_daemon(args.port, args.data_dir.as_deref()).await {
        Ok(found) => found,
        Err(e) => {
            eprintln!("{e}");
            return 2;
        }
    };
    match args.action {
        Action::Status { json } => match status(&http, &base).await {
            Ok(v) if json => {
                println!("{}", serde_json::to_string_pretty(&v).unwrap_or_default());
                0
            }
            Ok(v) => {
                print_status(&v);
                0
            }
            Err(e) => {
                eprintln!("{e}");
                1
            }
        },
        Action::Link {
            account_url,
            root,
            no_wait,
        } => {
            let r = http
                .post(format!("{base}/api/cloud/link-code"))
                .json(&json!({ "account_url": account_url, "root_fingerprint": root }))
                .send()
                .await;
            let v: Value = match r {
                Ok(r) => {
                    let ok = r.status().is_success();
                    let v: Value = r.json().await.unwrap_or(Value::Null);
                    if !ok {
                        eprintln!(
                            "Could not connect the Fondation Connect environment: {}",
                            v["error"]["message"].as_str().unwrap_or("unknown error")
                        );
                        return 1;
                    }
                    v
                }
                Err(e) => {
                    eprintln!("Could not connect the Fondation Connect environment: {e}");
                    return 1;
                }
            };
            match link_text(&v) {
                Ok(text) => println!("{text}"),
                Err(e) => {
                    eprintln!("{e}");
                    return 1;
                }
            }
            if no_wait {
                return 0;
            }
            let deadline = Instant::now() + Duration::from_secs(10 * 60 + 15);
            while Instant::now() < deadline {
                tokio::time::sleep(Duration::from_secs(2)).await;
                let Ok(st) = status(&http, &base).await else {
                    continue;
                };
                match st["status"].as_str().unwrap_or("") {
                    "linked" => {
                        // Wait for the relay socket, so "enabled" means reachable.
                        let until = Instant::now() + Duration::from_secs(20);
                        while Instant::now() < until {
                            if status(&http, &base)
                                .await
                                .is_ok_and(|s| s["relay"] == "online")
                            {
                                break;
                            }
                            tokio::time::sleep(Duration::from_millis(500)).await;
                        }
                        println!();
                        println!("Linked. Fondation Connect enabled.");
                        if let Some(fpr) = st["root_fingerprint"].as_str() {
                            println!(
                                "Account root: {fpr} (compare it with Settings > Fondation Connect on your Mac)."
                            );
                        }
                        return 0;
                    }
                    "rejected" | "revoked" => {
                        eprintln!("The link was refused.");
                        return 1;
                    }
                    _ => {}
                }
            }
            eprintln!("The code expired. Run `fondationd connect link` again.");
            1
        }
        Action::Unlink { local } => {
            let r = http
                .post(format!("{base}/api/cloud/unlink"))
                .json(&json!({ "local_only": local }))
                .send()
                .await;
            match r {
                Ok(r) if r.status().is_success() => {
                    let v: Value = r.json().await.unwrap_or(Value::Null);
                    if v["account"] == "removed" {
                        println!(
                            "Fondation Connect access was revoked and a host space is now available."
                        );
                    } else {
                        println!(
                            "Unlinked on this machine. It stays on your Fondation Connect account and keeps its host space. Deregister it in Settings > Fondation Connect to free it."
                        );
                    }
                    0
                }
                Ok(r) => {
                    let v: Value = r.json().await.unwrap_or(Value::Null);
                    eprintln!(
                        "{}",
                        v["error"]["message"]
                            .as_str()
                            .unwrap_or("Could not unlink.")
                    );
                    1
                }
                Err(e) => {
                    eprintln!("Could not unlink: {e}");
                    1
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diagnosis_names_the_next_step() {
        assert!(diagnosis(&json!({"status": "unlinked"})).contains("fondationd connect link"));
        assert!(
            diagnosis(&json!({"status": "linked", "enabled": false}))
                .contains("keeps its host space")
        );
        assert!(
            diagnosis(&json!({"status": "linked", "enabled": true, "relay": "offline"}))
                .contains("other devices cannot reach this environment")
        );
        assert!(
            diagnosis(&json!({"status": "revoked"}))
                .contains("no longer on your Fondation Connect account")
        );
        assert!(
            diagnosis(&json!({"status": "linked", "enabled": true, "relay": "online"}))
                .starts_with("Fondation Connect is on.")
        );
    }

    #[test]
    fn link_prints_the_thirteen_character_code() {
        let v = json!({"name": "box", "code": "QYBE-BVNM", "code_v2": "783A-MRRV-TGP8-1"});
        let text = link_text(&v).unwrap();
        assert!(text.contains("    783A-MRRV-TGP8-1\n"), "{text}");
        assert!(!text.contains("QYBE-BVNM"), "{text}");
        assert!(text.contains("asks for a shorter code"), "{text}");
        // A running daemon that is older than this command sends no `code_v2`.
        let old = link_text(&json!({"name": "box", "code": "QYBE-BVNM"})).unwrap_err();
        assert!(old.contains("Restart"), "{old}");
        assert!(!old.contains("QYBE"), "{old}");
    }

    #[test]
    fn status_shows_the_code_while_the_machine_waits() {
        let waiting =
            json!({"status": "pending", "code": "QYBE-BVNM", "code_v2": "783A-MRRV-TGP8-1"});
        assert!(diagnosis(&waiting).contains("783A-MRRV-TGP8-1"));
        assert!(!diagnosis(&waiting).contains("QYBE"));
        let old = json!({"status": "pending", "code": "QYBE-BVNM"});
        assert!(!diagnosis(&old).contains("QYBE"));
    }
}
