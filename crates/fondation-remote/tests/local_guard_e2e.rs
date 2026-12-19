//! Local guard over a real listener with peer addresses recorded, as `serve_http` runs it:
//! Host allowlist (DNS rebinding), Origin check (CSRF and cross-site WebSocket), no CORS, and
//! and the API token: for every request that is not local, and for local writes, WebSocket
//! upgrades and private reads (SEC1).

use std::net::SocketAddr;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router, local_guard};
use fondation_store::FondationStore;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

async fn spawn(bind: &str) -> (SocketAddr, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind(bind).await.unwrap();
    let addr = listener.local_addr().unwrap();
    let rt = FondationRuntime::new(id, store, assets, reg, addr.port());
    let app = build_router(rt).into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    (addr, dir)
}

/// Sends one raw HTTP/1.1 request (so Host and Origin are exactly what a browser would send)
/// and returns the status code and the raw head.
async fn raw(
    addr: SocketAddr,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
) -> (u16, String) {
    let mut s = TcpStream::connect(addr).await.unwrap();
    let mut req = format!("{method} {path} HTTP/1.1\r\n");
    for (k, v) in headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    if method != "GET" && method != "HEAD" {
        req.push_str("Content-Type: application/json\r\nContent-Length: 2\r\n");
    }
    req.push_str("Connection: close\r\n\r\n");
    if method != "GET" && method != "HEAD" {
        req.push_str("{}");
    }
    s.write_all(req.as_bytes()).await.unwrap();
    let mut buf = vec![0u8; 4096];
    let mut got = Vec::new();
    // The head is enough: a 101 upgrade never closes, so stop at the blank line.
    loop {
        let n = tokio::time::timeout(std::time::Duration::from_secs(5), s.read(&mut buf))
            .await
            .expect("response in time")
            .unwrap();
        if n == 0 {
            break;
        }
        got.extend_from_slice(&buf[..n]);
        if got.windows(4).any(|w| w == b"\r\n\r\n") {
            break;
        }
    }
    let text = String::from_utf8_lossy(&got).to_string();
    let code = text
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse().ok())
        .unwrap_or(0);
    (code, text)
}

const WS: [(&str, &str); 4] = [
    ("Upgrade", "websocket"),
    ("Connection", "Upgrade"),
    ("Sec-WebSocket-Version", "13"),
    ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="),
];

fn with<'a>(base: &[(&'a str, &'a str)], more: &[(&'a str, &'a str)]) -> Vec<(&'a str, &'a str)> {
    base.iter().chain(more.iter()).copied().collect()
}

#[tokio::test]
async fn host_and_origin_rules_on_a_real_listener() {
    let (addr, _dir) = spawn("127.0.0.1:0").await;
    let port = addr.port();
    let lo = format!("127.0.0.1:{port}");
    let localhost = format!("localhost:{port}");
    let self_origin = format!("http://127.0.0.1:{port}");

    // Native client: loopback Host, no Origin.
    let (c, head) = raw(addr, "GET", "/api/health", &[("Host", &lo)]).await;
    assert_eq!(c, 200, "{head}");
    assert!(
        !head
            .to_ascii_lowercase()
            .contains("access-control-allow-origin"),
        "no CORS header: {head}"
    );
    let (c, _) = raw(addr, "GET", "/api/health", &[("Host", &localhost)]).await;
    assert_eq!(c, 200);

    // DNS rebinding: the page's own name in Host.
    for host in [
        "evil.example",
        "evil.example:7433",
        "localhost.evil.example",
    ] {
        let (c, _) = raw(addr, "GET", "/api/shell", &[("Host", host)]).await;
        assert_eq!(c, 403, "{host}");
        let (c, _) = raw(addr, "POST", "/api/dispatch", &[("Host", host)]).await;
        assert_eq!(c, 403, "{host}");
    }

    // CSRF: a foreign page posting to the daemon.
    for origin in ["https://evil.example", "null", "http://localhost:3000"] {
        let (c, _) = raw(
            addr,
            "POST",
            "/api/dispatch",
            &[("Host", &lo), ("Origin", origin)],
        )
        .await;
        assert_eq!(c, 403, "{origin}");
    }
    // Same request without Origin (native) or same-origin, with the API token, passes the
    // guard (the route then answers on its own: the empty body is not a valid command).
    let auth = format!("Bearer {}", local_guard::ensure_token(_dir.path()).unwrap());
    let (c, _) = raw(
        addr,
        "POST",
        "/api/dispatch",
        &[("Host", &lo), ("Authorization", &auth)],
    )
    .await;
    assert!(c != 403 && c != 401 && c != 0, "native POST got {c}");
    let (c, _) = raw(
        addr,
        "POST",
        "/api/dispatch",
        &[
            ("Host", &lo),
            ("Origin", &self_origin),
            ("Authorization", &auth),
        ],
    )
    .await;
    assert!(c != 403 && c != 401 && c != 0, "same-origin POST got {c}");

    // Preflight: no permissive CORS answer any more.
    let (_, head) = raw(
        addr,
        "OPTIONS",
        "/api/dispatch",
        &[
            ("Host", &lo),
            ("Origin", "https://evil.example"),
            ("Access-Control-Request-Method", "POST"),
        ],
    )
    .await;
    assert!(
        !head
            .to_ascii_lowercase()
            .contains("access-control-allow-origin"),
        "{head}"
    );
}

#[tokio::test]
async fn websocket_upgrades_follow_the_same_rules() {
    let (addr, dir) = spawn("127.0.0.1:0").await;
    let lo = format!("127.0.0.1:{}", addr.port());
    let auth = format!("Bearer {}", local_guard::ensure_token(dir.path()).unwrap());
    for path in ["/ws", "/ws-json"] {
        let (c, head) = raw(
            addr,
            "GET",
            path,
            &with(&WS, &[("Host", &lo), ("Authorization", &auth)]),
        )
        .await;
        assert_eq!(c, 101, "native upgrade {path}: {head}");
        // SEC1: a local upgrade without the token is refused.
        let (c, _) = raw(addr, "GET", path, &with(&WS, &[("Host", &lo)])).await;
        assert_eq!(c, 401, "tokenless upgrade {path}");
        let (c, _) = raw(
            addr,
            "GET",
            path,
            &with(
                &WS,
                &[
                    ("Host", &lo),
                    ("Origin", "https://evil.example"),
                    ("Authorization", &auth),
                ],
            ),
        )
        .await;
        assert_eq!(c, 403, "cross-site upgrade {path}");
        let (c, _) = raw(
            addr,
            "GET",
            path,
            &with(
                &WS,
                &[
                    ("Host", "rebind.example"),
                    ("Origin", "http://rebind.example"),
                ],
            ),
        )
        .await;
        assert_eq!(c, 403, "rebinding upgrade {path}");
    }
    // The tungstenite client the CLI uses sends no Origin and connects with the token.
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let mut req = format!("ws://{lo}/ws-json").into_client_request().unwrap();
    req.headers_mut()
        .insert("authorization", auth.parse().unwrap());
    let (ws, _) = tokio_tungstenite::connect_async(req)
        .await
        .expect("native ws");
    drop(ws);
}

/// SEC1 on a real listener: on loopback, writes, WebSocket upgrades and pairing links need the
/// API token; plain reads and `GET /api/health` stay open.
#[tokio::test]
async fn loopback_needs_the_token_for_writes_sockets_and_pairing() {
    let (addr, dir) = spawn("127.0.0.1:0").await;
    let lo = format!("127.0.0.1:{}", addr.port());
    let auth = format!("Bearer {}", local_guard::ensure_token(dir.path()).unwrap());
    for (method, path) in [
        ("POST", "/api/dispatch"),
        ("GET", "/api/pair"),
        ("GET", "/api/pair/scoped?scopes=all&label=x"),
        ("GET", "/api/pair/clients"),
    ] {
        let (c, head) = raw(addr, method, path, &[("Host", &lo)]).await;
        assert_eq!(c, 401, "{method} {path}: {head}");
        assert!(head.contains("local_token_required") || head.contains("www-authenticate"));
        let (c, _) = raw(
            addr,
            method,
            path,
            &[("Host", &lo), ("Authorization", &auth)],
        )
        .await;
        assert!(
            c != 401 && c != 403 && c != 0,
            "{method} {path} with token got {c}"
        );
    }
    let (c, _) = raw(addr, "GET", "/ws", &with(&WS, &[("Host", &lo)])).await;
    assert_eq!(c, 401);
    for path in ["/api/health", "/api/shell"] {
        let (c, _) = raw(addr, "GET", path, &[("Host", &lo)]).await;
        assert_eq!(c, 200, "{path}");
    }
}

#[tokio::test]
async fn proxied_requests_need_the_api_token() {
    let (addr, dir) = spawn("127.0.0.1:0").await;
    let token = local_guard::ensure_token(dir.path()).unwrap();
    let auth = format!("Bearer {token}");
    // `tailscale serve` reaches the daemon from loopback with the tailnet name as Host.
    let ts = "mac.tail1234.ts.net";
    let (c, head) = raw(addr, "GET", "/api/shell", &[("Host", ts)]).await;
    assert_eq!(c, 401, "{head}");
    assert!(
        head.to_ascii_lowercase()
            .contains("www-authenticate: bearer")
    );
    let (c, _) = raw(
        addr,
        "GET",
        "/api/shell",
        &[("Host", ts), ("Authorization", "Bearer wrong")],
    )
    .await;
    assert_eq!(c, 401);
    let (c, _) = raw(
        addr,
        "GET",
        "/api/shell",
        &[("Host", ts), ("Authorization", &auth)],
    )
    .await;
    assert_eq!(c, 200);
    let (c, _) = raw(addr, "GET", "/api/health", &[("Host", ts)]).await;
    assert_eq!(c, 200, "health stays open");
}

/// LAN peer for real: listen on every interface and connect from this machine's own LAN
/// address. Skipped when the machine has no non-loopback IPv4 address.
#[tokio::test]
async fn lan_peers_need_the_api_token() {
    let Some(lan_ip) = local_lan_ip() else {
        eprintln!("no LAN address, skipped");
        return;
    };
    let (addr, dir) = spawn("0.0.0.0:0").await;
    let target = SocketAddr::new(lan_ip, addr.port());
    if TcpStream::connect(target).await.is_err() {
        eprintln!("LAN address not reachable, skipped");
        return;
    }
    let host = target.to_string();
    let token = local_guard::ensure_token(dir.path()).unwrap();
    let (c, _) = raw(target, "GET", "/api/shell", &[("Host", &host)]).await;
    assert_eq!(c, 401);
    let (c, _) = raw(target, "POST", "/api/dispatch", &[("Host", &host)]).await;
    assert_eq!(c, 401);
    let auth = format!("Bearer {token}");
    let (c, _) = raw(
        target,
        "GET",
        "/api/shell",
        &[("Host", &host), ("Authorization", &auth)],
    )
    .await;
    assert_eq!(c, 200);
    let (c, _) = raw(
        target,
        "GET",
        "/ws",
        &with(&WS, &[("Host", &host), ("Authorization", &auth)]),
    )
    .await;
    assert_eq!(c, 101);
    let (c, _) = raw(target, "GET", "/ws", &with(&WS, &[("Host", &host)])).await;
    assert_eq!(c, 401);
}

fn local_lan_ip() -> Option<std::net::IpAddr> {
    // No packet is sent: connecting a UDP socket only picks the outgoing interface.
    let s = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    s.connect("192.0.2.1:9").ok()?;
    let ip = s.local_addr().ok()?.ip();
    (!ip.is_loopback() && !ip.is_unspecified()).then_some(ip)
}
