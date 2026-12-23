//! `attach_local`: the daemon of this machine without pairing. The daemon runs in the test process
//! and its data folder is filled as `fondationd up` does; `the_real_program_is_followed` runs the
//! program itself (ignored by default, it needs a built `fondationd`).

mod support;

use std::path::Path;

use fondation_client_core::{
    ClientError, ConnectionState, FondationClient, RequestMethod, RequestOptions,
};
use support::rig::{new_client, until};

async fn shell_status(c: &FondationClient) -> Result<u16, ClientError> {
    c.request(
        RequestMethod::Get,
        "/api/shell".into(),
        vec![],
        None,
        RequestOptions::default(),
    )
    .await
    .map(|r| r.status)
}

fn text(p: &Path) -> String {
    p.to_string_lossy().into_owned()
}

// Windows also wants the daemon's lock on the folder, which only the real program takes.
#[cfg(not(windows))]
mod in_process {
    use std::sync::{Arc, Mutex};

    use super::*;
    use support::TestDaemon;

    #[tokio::test(flavor = "multi_thread")]
    async fn a_local_daemon_is_attached_without_pairing_and_followed() {
        let mut d = TestDaemon::start().await;
        d.publish();
        let data = tempfile::tempdir().unwrap();
        let (c, store, _, log) = new_client(data.path());
        c.attach_local(Some(d.addr.port()), Some(text(d.dir.path())))
            .await
            .unwrap();
        c.start();
        until("online", || c.connection_state() == ConnectionState::Online).await;
        // A write needs the token, even on loopback.
        c.put_kv("core1.local".into(), "1".into()).await.unwrap();

        let mut tokens = vec![d.api_token.clone()];
        let old_port = d.addr.port();
        d.restart_elsewhere().await;
        tokens.push(d.api_token.clone());
        assert_ne!(old_port, d.addr.port());
        assert_ne!(tokens[0], tokens[1]);
        until("offline", || {
            c.connection_state() != ConnectionState::Online
        })
        .await;
        // `daemon.json` is still the old one: an error, and the client stays attached.
        assert!(matches!(
            shell_status(&c).await,
            Err(ClientError::Network { .. })
        ));
        d.publish();
        until("online on the new port", || {
            c.connection_state() == ConnectionState::Online
        })
        .await;
        c.put_kv("core1.local".into(), "2".into()).await.unwrap();

        // Same port, another token: found at the first refusal, without the stream.
        c.stop();
        let port = d.addr.port();
        let token = uuid::Uuid::new_v4().simple().to_string();
        d.stop().await;
        std::fs::write(d.dir.path().join("api-token"), &token).unwrap();
        d.restart().await;
        assert_eq!(port, d.addr.port());
        tokens.push(token);
        c.put_kv("core1.local".into(), "3".into()).await.unwrap();

        // The token is nowhere but in memory.
        assert!(store.0.lock().unwrap().is_empty());
        let lines = log.0.lock().unwrap().join("\n");
        for t in &tokens {
            assert!(!lines.contains(t.as_str()), "a token was logged");
        }
        for f in std::fs::read_dir(data.path()).unwrap() {
            let bytes = std::fs::read(f.unwrap().path()).unwrap();
            for t in &tokens {
                assert!(!bytes.windows(t.len()).any(|w| w == t.as_bytes()));
            }
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_client_attached_before_the_daemon_runs_waits_for_it() {
        let d = TestDaemon::start().await;
        let data = tempfile::tempdir().unwrap();
        let (c, ..) = new_client(data.path());
        let e = c.attach_local(None, Some(text(d.dir.path()))).await;
        assert!(matches!(e, Err(ClientError::Network { .. })), "{e:?}");
        c.start();
        d.publish();
        until("online", || c.connection_state() == ConnectionState::Online).await;
    }

    /// A daemon that was killed leaves a `daemon.json`; another program took its port.
    #[tokio::test(flavor = "multi_thread")]
    async fn an_impostor_on_the_port_never_sees_the_token() {
        let d = TestDaemon::start().await;
        d.publish();
        let heard = Arc::new(Mutex::new(Vec::<String>::new()));
        let h = heard.clone();
        let app = axum::Router::new().fallback(move |req: axum::extract::Request| {
            h.lock()
                .unwrap()
                .push(format!("{} {:?}", req.uri(), req.headers()));
            async { r#"{"environment_id":"env_of_someone_else"}"# }
        });
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        tokio::spawn(async move {
            let _ = axum::serve(l, app).await;
        });
        std::fs::write(
            d.dir.path().join("daemon.json"),
            format!(r#"{{"pid":1,"port":{port}}}"#),
        )
        .unwrap();
        let data = tempfile::tempdir().unwrap();
        let (c, ..) = new_client(data.path());
        let e = c.attach_local(None, Some(text(d.dir.path()))).await;
        assert!(matches!(e, Err(ClientError::Network { .. })), "{e:?}");
        assert!(shell_status(&c).await.is_err());
        let heard = heard.lock().unwrap().join("\n");
        assert!(heard.contains("/api/health"), "{heard}");
        assert!(!heard.contains("/api/shell") && !heard.contains("authorization"));
        assert!(!heard.contains(&d.api_token));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_folder_that_does_not_fit_changes_nothing() {
    let data = tempfile::tempdir().unwrap();
    let (c, ..) = new_client(data.path());
    let empty = tempfile::tempdir().unwrap();
    let e = c.attach_local(Some(7480), Some(text(empty.path()))).await;
    assert!(matches!(e, Err(ClientError::InvalidState { .. })), "{e:?}");
    let e = c.attach_local(None, Some("relative/dir".into())).await;
    assert!(matches!(e, Err(ClientError::Server { code: 400, .. })));
    assert!(matches!(
        shell_status(&c).await,
        Err(ClientError::InvalidState { .. })
    ));
}

/// `fondationd up` on a data folder of its own, stopped and started again on another port.
/// `cargo build -p fondationd && cargo test -p fondation-client-core --test local -- --ignored`
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs a built fondationd (FONDATION_DAEMON_BIN, or target/debug)"]
async fn the_real_program_is_followed() {
    struct Child(std::process::Child);
    impl Drop for Child {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let bin = std::env::var_os("FONDATION_DAEMON_BIN").map_or_else(
        || {
            let mut p = std::env::current_exe().unwrap();
            p.pop();
            p.pop();
            p.join(format!("fondationd{}", std::env::consts::EXE_SUFFIX))
        },
        Into::into,
    );
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("daemon-data");
    let up = || {
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let child = std::process::Command::new(&bin)
            .args(["up", "--port", &port.to_string(), "--data-dir"])
            .arg(&dir)
            .env("HOME", home.path())
            .env("USERPROFILE", home.path())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        (Child(child), port)
    };
    let (first, port) = up();
    let data = tempfile::tempdir().unwrap();
    let (c, ..) = new_client(data.path());
    until("daemon.json", || dir.join("daemon.json").is_file()).await;
    c.attach_local(Some(port), Some(text(&dir))).await.unwrap();
    c.start();
    until("online", || c.connection_state() == ConnectionState::Online).await;
    c.put_kv("core1.local".into(), "1".into()).await.unwrap();
    drop(first);
    let (_second, again) = up();
    assert_ne!(port, again);
    until("offline", || {
        c.connection_state() != ConnectionState::Online
    })
    .await;
    until("online again", || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    c.put_kv("core1.local".into(), "2".into()).await.unwrap();
}
