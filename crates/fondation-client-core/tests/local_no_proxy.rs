//! The daemon of this machine is reached directly: a proxy of the system would get the API token.
//! Alone in its file: it sets the proxy variables of the process, read when a client is made.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

use fondation_client_core::{
    ClientEvent, ClientObserver, FondationClient, LogLevel, Logger, SecureStore,
};

struct Quiet;
impl SecureStore for Quiet {
    fn get(&self, _: String) -> Option<String> {
        None
    }
    fn set(&self, _: String, _: String) {}
    fn remove(&self, _: String) {}
}
impl ClientObserver for Quiet {
    fn on_event(&self, _: ClientEvent) {}
}
impl Logger for Quiet {
    fn log(&self, _: LogLevel, _: String) {}
}

/// Answers 500 to every connection and counts them.
fn server() -> (u16, Arc<AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let hits = Arc::new(AtomicUsize::new(0));
    let seen = Arc::clone(&hits);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            seen.fetch_add(1, SeqCst);
            let _ = stream.read(&mut [0u8; 4096]);
            let _ = stream.write_all(
                b"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            );
        }
    });
    (port, hits)
}

#[test]
fn a_loopback_daemon_is_never_reached_through_the_system_proxy() {
    let (proxy, through_proxy) = server();
    let (daemon, direct) = server();
    // SAFETY: the only test of this process, before any other thread reads the environment.
    unsafe {
        std::env::set_var("HTTP_PROXY", format!("http://127.0.0.1:{proxy}"));
        std::env::set_var("http_proxy", format!("http://127.0.0.1:{proxy}"));
        std::env::remove_var("NO_PROXY");
        std::env::remove_var("no_proxy");
    }
    let dir = tempfile::tempdir().unwrap();
    let client = FondationClient::new(
        dir.path().to_string_lossy().into_owned(),
        Arc::new(Quiet),
        Arc::new(Quiet),
        Arc::new(Quiet),
    )
    .unwrap();
    let rt = tokio::runtime::Runtime::new().unwrap();
    for host in ["127.0.0.1", "localhost"] {
        let base = format!("http://{host}:{daemon}");
        assert!(
            rt.block_on(client.attach(base, Some("secret".into())))
                .is_err()
        );
    }
    assert_eq!(through_proxy.load(SeqCst), 0, "the proxy got the token");
    assert_eq!(direct.load(SeqCst), 2);
}
