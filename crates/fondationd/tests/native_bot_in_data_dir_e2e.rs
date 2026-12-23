//! Windows: the logon task starts `fondationd up` with the data folder as its working folder.
//! A native bot turn then runs as from any other folder: `C:` alone opens the current folder of
//! the drive, so a path rule that opened it took the data folder for the whole drive and every
//! turn ended with `home_unavailable`.
#![cfg(windows)]

#[allow(dead_code)]
#[path = "../../fondation-bots/tests/support/fake_vendor.rs"]
mod fake_vendor;

use std::net::TcpListener;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use fake_vendor::FakeVendor;
use serde_json::{Value, json};

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

#[tokio::test]
async fn a_native_turn_runs_when_the_daemon_starts_in_its_data_folder() {
    let answer: Value = serde_json::from_str(include_str!(
        "../../fondation-bots/tests/fixtures/native/anthropic_end_turn.json"
    ))
    .unwrap();
    let vendor = FakeVendor::start(vec![(200, answer, None)]).await;

    // The layout of an installed daemon: the data folder is inside the profile.
    let tmp = tempfile::tempdir().unwrap();
    let profile = tmp.path().join("Jean Dupont");
    let data = profile.join("AppData").join("Local").join("Fondation");
    std::fs::create_dir_all(&data).unwrap();
    let port = free_port();
    let mut child = Kill(
        Command::new(env!("CARGO_BIN_EXE_fondationd"))
            .arg("--data-dir")
            .arg(&data)
            .args(["up", "--port", &port.to_string()])
            .current_dir(&data)
            .env_remove("HOME")
            .env("USERPROFILE", &profile)
            .env("FONDATION_BOTS_NATIVE_BASE_URL", &vendor.base_url)
            // The bot's client goes to the fake vendor on loopback, whatever proxy this account has.
            .env("NO_PROXY", "127.0.0.1")
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
            .env("RUST_LOG", "info")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn fondationd"),
    );
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .no_proxy()
        .build()
        .unwrap();
    let base = format!("http://127.0.0.1:{port}");
    let started = Instant::now();
    while !http
        .get(format!("{base}/api/health"))
        .send()
        .await
        .is_ok_and(|r| r.status().is_success())
    {
        assert!(child.0.try_wait().unwrap().is_none(), "the daemon exited");
        assert!(started.elapsed() < Duration::from_secs(60), "no answer");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let token = std::fs::read_to_string(data.join("api-token")).expect("api-token");
    let send = async |method: reqwest::Method, path: &str, body: Value| {
        let r = http
            .request(method, format!("{base}{path}"))
            .bearer_auth(token.trim())
            .json(&body)
            .send()
            .await
            .unwrap();
        let status = r.status();
        let text = r.text().await.unwrap();
        assert!(status.is_success(), "{path}: {status} {text}");
        serde_json::from_str::<Value>(&text).unwrap_or(Value::Null)
    };

    let put = reqwest::Method::PUT;
    let post = reqwest::Method::POST;
    let key = json!({ "key": "sk-ant-test-0000" });
    send(put, "/api/bots/native/keys/anthropic", key).await;
    let vendors = send(
        reqwest::Method::GET,
        "/api/bots/native/vendors",
        Value::Null,
    )
    .await;
    let anthropic = vendors
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["vendor"] == "anthropic")
        .unwrap();
    let new_bot = json!({
        "name": "Scout",
        "avatar": "a",
        "template": "empty",
        "engine": {
            "kind": "native",
            "vendor": "anthropic",
            "model": anthropic["defaultModel"],
            "secretId": anthropic["secretId"],
        },
    });
    let bot = send(post.clone(), "/api/bots", new_bot).await;
    let id = bot["id"].as_str().unwrap();
    let hello = json!({ "body": "hello" });
    send(post, &format!("/api/bots/{id}/inbox"), hello).await;

    // The entry ends `done` only when the turn ran and the vendor answered.
    let db = rusqlite::Connection::open(data.join("state.sqlite")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    let asked = Instant::now();
    let state = loop {
        let state: String = db
            .query_row("SELECT state FROM bot_inbox WHERE bot_id = ?1", [id], |r| {
                r.get(0)
            })
            .unwrap();
        if !["pending", "running"].contains(&state.as_str()) {
            break state;
        }
        assert!(asked.elapsed() < Duration::from_secs(60), "still {state}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    drop(db);
    drop(child);
    let logs: String = std::fs::read_dir(data.join("logs"))
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| std::fs::read_to_string(e.path()).unwrap_or_default())
        .collect();
    assert!(!logs.contains("home_unavailable"), "{logs}");
    assert_eq!(state, "done", "{logs}");
    let requests = vendor.requests.lock();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].path, "/v1/messages");
}

/// Kills the daemon when the test ends, passed or not.
struct Kill(std::process::Child);

impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
