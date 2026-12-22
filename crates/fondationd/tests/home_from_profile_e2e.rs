//! Windows: the logon task starts `fondationd up` without `HOME`. The daemon takes
//! `%USERPROFILE%` instead: the native bot engine finds its home (no `bot_native_home_unset`)
//! and a folder under `~` lands in the profile.
#![cfg(windows)]

use std::net::TcpListener;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

#[tokio::test]
async fn up_without_home_uses_the_profile() {
    let tmp = tempfile::tempdir().unwrap();
    let profile = tmp.path().join("Jean Dupont");
    std::fs::create_dir_all(&profile).unwrap();
    let data = tmp.path().join("data");
    let log = tmp.path().join("stdout.log");
    let port = free_port();
    let mut child = Kill(
        Command::new(env!("CARGO_BIN_EXE_fondationd"))
            .arg("--data-dir")
            .arg(&data)
            .args(["up", "--port", &port.to_string()])
            .env_remove("HOME")
            .env_remove("FONDATION_NO_PROJECT_DIR")
            .env("USERPROFILE", &profile)
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
            .env("RUST_LOG", "info")
            .stdout(std::fs::File::create(&log).unwrap())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn fondationd"),
    );
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(5))
        .no_proxy()
        .build()
        .unwrap();
    let base = format!("http://127.0.0.1:{port}");
    let t0 = Instant::now();
    loop {
        if http
            .get(format!("{base}/api/health"))
            .send()
            .await
            .is_ok_and(|r| r.status().is_success())
        {
            break;
        }
        assert!(child.0.try_wait().unwrap().is_none(), "the daemon exited");
        assert!(t0.elapsed() < Duration::from_secs(30), "no answer");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let token = std::fs::read_to_string(data.join("api-token")).expect("api-token");
    let r = http
        .post(format!("{base}/api/shell/no-project"))
        .bearer_auth(token.trim())
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    let body: serde_json::Value = r.json().await.unwrap();
    let root = body["rootPath"]
        .as_str()
        .or(body["root_path"].as_str())
        .unwrap_or_else(|| panic!("{body}"));
    assert_eq!(
        std::path::Path::new(root),
        profile.join(".fondation").join("no-project"),
        "{body}"
    );

    drop(child);
    let logged = std::fs::read_to_string(&log).unwrap_or_default();
    let file_logs: String = std::fs::read_dir(data.join("logs"))
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| std::fs::read_to_string(e.path()).unwrap_or_default())
        .collect();
    assert!(
        !logged.contains("bot_native_home_unset") && !file_logs.contains("bot_native_home_unset"),
        "{logged}"
    );
}

/// Kills the daemon when the test ends, passed or not.
struct Kill(std::process::Child);

impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
