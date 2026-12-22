//! Plan task 1.9 (audit C9): the search index refill runs after the listener is bound, on the
//! blocking pool. A data directory without `search_index` used to hold `fondationd up` until
//! the whole history was reindexed; now `/api/health` answers during the refill and
//! `/api/diagnostics` says `search_rebuilding`.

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
async fn listener_answers_health_before_index_rebuild_ends() {
    let dir = tempfile::tempdir().unwrap();
    let port = free_port();
    // A new data directory has no `search_index`: the refill is pending at open. The test
    // hook holds it for 6 s, far longer than the boot budget.
    let mut child = Command::new(env!("CARGO_BIN_EXE_fondationd"))
        .arg("--data-dir")
        .arg(dir.path())
        .args(["up", "--port", &port.to_string()])
        .env("FONDATION_DIRECT_DISABLED", "1")
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .env("FONDATION_TEST_SEARCH_REBUILD_DELAY_MS", "6000")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn fondationd");
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(2))
        .build()
        .unwrap();
    let base = format!("http://127.0.0.1:{port}");
    let t0 = Instant::now();
    let mut healthy_after = None;
    while t0.elapsed() < Duration::from_secs(20) {
        if let Ok(r) = http.get(format!("{base}/api/health")).send().await
            && r.status().is_success()
        {
            healthy_after = Some(t0.elapsed());
            break;
        }
        assert!(child.try_wait().unwrap().is_none(), "the daemon exited");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let diag = async |http: &reqwest::Client| -> serde_json::Value {
        http.get(format!("{base}/api/diagnostics"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap()
    };
    let during = diag(&http).await;
    let healthy_after = healthy_after.expect("the daemon answers /api/health");
    // Process start included: well under the 6 s the refill is held for.
    assert!(
        healthy_after < Duration::from_secs(4),
        "health answered after {healthy_after:?}"
    );
    assert_eq!(during["search_rebuilding"], true, "{during}");
    // Windows: `up` writes its own log, in `<data_dir>\logs` for a data dir that is not the
    // default one.
    #[cfg(windows)]
    {
        let log = dir.path().join("logs").join("fondationd.log");
        let t1 = Instant::now();
        while std::fs::metadata(&log).map_or(0, |m| m.len()) == 0 {
            assert!(
                t1.elapsed() < Duration::from_secs(10),
                "{} is missing or empty",
                log.display()
            );
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    let mut done = false;
    while t0.elapsed() < Duration::from_secs(30) {
        if diag(&http).await["search_rebuilding"] == false {
            done = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let _ = child.kill();
    let _ = child.wait();
    assert!(done, "the refill ends and diagnostics says so");
}
