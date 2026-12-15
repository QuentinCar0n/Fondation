//! `fondationd connect link|status|unlink` (T3 parity: `t3 connect link|status|unlink`).
//!
//! The commands talk to the running daemon on its loopback API (`/api/cloud/*`, which the
//! relay never exposes). `link` prints a code to type in Fondation on an approved Mac or
//! iPhone (Settings > Fondation Connect > Link a machine), then waits for the approval.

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
    pub action: Action,
}

fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .build()
        .expect("http client")
}

/// The daemon to talk to: `--port`, else `FONDATION_PORT`, else the CLI daemon (7433), else
/// the daemon embedded in Fondation.app (50338).
async fn find_daemon(http: &reqwest::Client, port: Option<u16>) -> Result<String, String> {
    let candidates: Vec<u16> = match port.or_else(|| {
        std::env::var("FONDATION_PORT")
            .ok()
            .and_then(|p| p.parse().ok())
    }) {
        Some(p) => vec![p],
        None => vec![7433, 50338],
    };
    for p in &candidates {
        let base = format!("http://127.0.0.1:{p}");
        if http
            .get(format!("{base}/api/cloud/status"))
            .timeout(Duration::from_secs(3))
            .send()
            .await
            .is_ok_and(|r| r.status().is_success())
        {
            return Ok(base);
        }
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

/// T3-style one-line diagnosis with the next step.
pub fn diagnosis(v: &Value) -> String {
    let status = v["status"].as_str().unwrap_or("unlinked");
    let enabled = v["enabled"].as_bool().unwrap_or(false);
    let relay = v["relay"].as_str().unwrap_or("disabled");
    match status {
        "unlinked" => "Not linked. Run `fondationd connect link` to make this environment available through Fondation Connect.".into(),
        "pending" => "Waiting for approval. Type the code in Fondation on your Mac or iPhone: Settings > Fondation Connect > Link a machine.".into(),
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
    let http = client();
    let base = match find_daemon(&http, args.port).await {
        Ok(b) => b,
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
            let code = v["code"].as_str().unwrap_or("????-????");
            println!(
                "Link {} to your Fondation Connect account.",
                v["name"].as_str().unwrap_or("this machine")
            );
            println!();
            println!("    {code}");
            println!();
            println!("On a Mac or iPhone already signed in to Fondation Connect, open");
            println!("Settings > Fondation Connect > Link a machine, and type this code.");
            println!("It expires in 10 minutes.");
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
}
