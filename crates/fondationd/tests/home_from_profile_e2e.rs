//! Windows: the logon task starts `fondationd up` without `HOME`. The daemon takes
//! `%USERPROFILE%` instead: the native bot engine finds its home (no `bot_native_home_unset`)
//! and a folder under `~` lands in the profile.
#![cfg(windows)]

mod support;

use std::process::{Command, Stdio};

use support::{Daemon, Started};

#[tokio::test]
async fn up_without_home_uses_the_profile() {
    let tmp = tempfile::tempdir().unwrap();
    let profile = tmp.path().join("Jean Dupont");
    std::fs::create_dir_all(&profile).unwrap();
    let data = tmp.path().join("data");
    let log = tmp.path().join("stdout.log");
    let daemon = Daemon::start(&data, Started::Daemon, |port| {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_fondationd"));
        cmd.arg("--data-dir")
            .arg(&data)
            .args(["up", "--port", &port.to_string()])
            .env_remove("HOME")
            .env_remove("FONDATION_NO_PROJECT_DIR")
            .env("USERPROFILE", &profile)
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
            .env("RUST_LOG", "info")
            .stdout(std::fs::File::create(&log).unwrap())
            .stderr(Stdio::null());
        cmd
    })
    .await;
    let http = support::http();
    let token = std::fs::read_to_string(data.join("api-token")).expect("api-token");
    let r = http
        .post(daemon.url("/api/shell/no-project"))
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

    drop(daemon);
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
