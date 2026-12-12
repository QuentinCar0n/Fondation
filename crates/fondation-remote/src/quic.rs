use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{AuthScope, FramePayload, WireFrame, PROTOCOL_VERSION};
use quinn::crypto::rustls::QuicServerConfig;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use tracing::{info, warn};

use crate::FondationRuntime;

/// Builds a mobile-tuned QUIC transport configuration (30s idle timeout, 15s keep-alive).
pub fn build_quic_transport_config() -> quinn::TransportConfig {
    let mut cfg = quinn::TransportConfig::default();
    cfg.keep_alive_interval(Some(Duration::from_secs(15)));
    if let Ok(timeout) = quinn::IdleTimeout::try_from(Duration::from_secs(30)) {
        cfg.max_idle_timeout(Some(timeout));
    }
    cfg
}

/// Generates an ephemeral self-signed TLS 1.3 cert for LAN/mobile QUIC transport.
#[allow(deprecated)]
pub fn build_quic_server_config() -> Result<(quinn::ServerConfig, Vec<u8>), String> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let cert = rcgen::generate_simple_self_signed(vec![
        "localhost".into(),
        "127.0.0.1".into(),
        "fondation.local".into(),
    ])
    .map_err(|e| e.to_string())?;
    let cert_der_bytes = cert.cert.der().to_vec();
    let cert_der = CertificateDer::from(cert_der_bytes.clone());
    let key_der = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(
        cert.key_pair.serialize_der(),
    ));

    let mut tls = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![cert_der], key_der)
        .map_err(|e| e.to_string())?;
    tls.alpn_protocols = vec![b"fondation/2".to_vec()];

    let quic_tls = QuicServerConfig::try_from(tls).map_err(|e| e.to_string())?;
    let mut server_cfg = quinn::ServerConfig::with_crypto(Arc::new(quic_tls));
    server_cfg.transport_config(Arc::new(build_quic_transport_config()));
    Ok((server_cfg, cert_der_bytes))
}

/// Spawns the live QUIC (`quinn`) server handling length-prefixed `WireFrame` streams.
pub fn spawn_quic_server(
    rt: Arc<FondationRuntime>,
    addr: SocketAddr,
) -> Result<(SocketAddr, Vec<u8>), String> {
    let (server_cfg, cert_der) = build_quic_server_config()?;
    let endpoint = quinn::Endpoint::server(server_cfg, addr).map_err(|e| e.to_string())?;
    let bound = endpoint.local_addr().map_err(|e| e.to_string())?;
    info!("fondationd QUIC listening on quic://{bound}");

    tokio::spawn(async move {
        while let Some(incoming) = endpoint.accept().await {
            let rt_conn = Arc::clone(&rt);
            tokio::spawn(async move {
                match incoming.await {
                    Ok(conn) => {
                        while let Ok((mut send, mut recv)) = conn.accept_bi().await {
                            let rt_s = Arc::clone(&rt_conn);
                            tokio::spawn(async move {
                                if let Ok(bytes) = recv.read_to_end(4 * 1024 * 1024).await {
                                    if let Ok(frame) = WireFrame::decode(&bytes) {
                                        let resp = handle_single_frame(&rt_s, frame).await;
                                        if let Ok(encoded) = resp.encode() {
                                            let _ = send.write_all(&encoded).await;
                                            let _ = send.finish();
                                        }
                                    }
                                }
                            });
                        }
                    }
                    Err(e) => warn!("quic accept error: {e}"),
                }
            });
        }
    });

    Ok((bound, cert_der))
}

pub(crate) async fn handle_single_frame(rt: &Arc<FondationRuntime>, frame: WireFrame) -> WireFrame {
    let req_id = frame.request_id;
    let payload = match frame.payload {
        FramePayload::Hello { .. } => FramePayload::Welcome {
            environment: rt.descriptor(),
            granted_scopes: AuthScope::ALL.to_vec(),
        },
        FramePayload::Ping { nonce } => FramePayload::Pong { nonce },
        FramePayload::GetShell => match rt.store.get_shell_snapshot(rt.descriptor()) {
            Ok(snapshot) => FramePayload::Shell { snapshot },
            Err(e) => FramePayload::Error {
                code: "store".into(),
                message: e.to_string(),
            },
        },
        FramePayload::Dispatch { envelope } => match rt.dispatch(envelope) {
            Ok(receipt) => FramePayload::Receipt { receipt },
            Err(e) => FramePayload::Error {
                code: "dispatch".into(),
                message: e,
            },
        },
        FramePayload::GetThreadPage {
            thread_id,
            before_ordinal,
            limit,
        } => match rt.store.get_thread_page(&thread_id, before_ordinal, limit) {
            Ok(page) => FramePayload::ThreadPage { page },
            Err(e) => FramePayload::Error {
                code: "not_found".into(),
                message: e.to_string(),
            },
        },
        FramePayload::GetDiff { thread_id } => {
            let cwd = rt
                .resolve_thread_cwd(&thread_id)
                .unwrap_or_else(|| std::path::PathBuf::from("."));
            let git = Arc::clone(&rt.git);
            match tokio::task::spawn_blocking(move || git.workspace_diff(&cwd)).await {
                Ok(Ok(files)) => FramePayload::Diff { files },
                _ => FramePayload::Diff { files: vec![] },
            }
        }
        FramePayload::Search { query, limit } => match rt.store.search(&query, limit as usize) {
            Ok(hits) => FramePayload::SearchResults { hits },
            Err(e) => FramePayload::Error {
                code: "search".into(),
                message: e.to_string(),
            },
        },
        FramePayload::GetTerminalSnapshot { terminal_id } => match rt.pty.snapshot(&terminal_id) {
            Ok(snapshot) => FramePayload::TerminalSnapshotData { snapshot },
            Err(e) => FramePayload::Error {
                code: "pty".into(),
                message: e.to_string(),
            },
        },
        _ => FramePayload::Pong { nonce: 0 },
    };
    WireFrame {
        protocol_version: PROTOCOL_VERSION,
        request_id: req_id,
        payload,
    }
}
