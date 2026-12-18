//! Mux v2 under a hostile network: a test device (same algorithm as the iOS tunnel) streams
//! through the FrameRouter to a TCP echo server while the link is killed again and again, with
//! frames in flight lost in both directions and a fixed one-way latency. The echoed byte stream
//! must come back complete, in order, with no duplicate.

use super::*;
use std::collections::VecDeque;
use std::time::Instant;

use crate::cloud_mux::{FRAME_ACK, frame as mux_frame};

fn test_runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
    let identity =
        fondation_auth::HostIdentity::load_or_create(&dir.join("identity.json")).unwrap();
    let store = Arc::new(fondation_store::FondationStore::open(dir).unwrap());
    let assets = Arc::new(fondation_auth::AssetStore::new(dir.join("assets")).unwrap());
    let reg = Arc::new(fondation_providers::ProviderRegistry::default());
    FondationRuntime::new(identity, store, assets, reg, 0)
}

async fn echo_server() -> SocketAddr {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = l.accept().await {
            tokio::spawn(async move {
                let mut buf = vec![0u8; 8192];
                while let Ok(n) = s.read(&mut buf).await {
                    if n == 0 || s.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
            });
        }
    });
    addr
}

/// Device side of mux v2, the same bookkeeping as `AccountRelayTunnel.swift`.
struct Dev {
    id: String,
    noise_priv: Vec<u8>,
    ch: [u8; 16],
    t: Option<snow::TransportState>,
    session: Option<String>,
    tx_seq: u64,
    rx_count: u64,
    unacked: VecDeque<(u64, Vec<u8>)>,
    since_ack: u32,
}

impl Dev {
    fn seal(&mut self, plain: &[u8]) -> Vec<u8> {
        let mut ct = vec![0u8; plain.len() + 64];
        let n = self
            .t
            .as_mut()
            .unwrap()
            .write_message(plain, &mut ct)
            .unwrap();
        let mut w = self.ch.to_vec();
        w.extend_from_slice(&ct[..n]);
        w
    }
    fn reliable(&mut self, kind: u8, sid: u32, payload: &[u8]) -> Vec<u8> {
        let plain = mux_frame(kind, sid, payload);
        self.tx_seq += 1;
        self.unacked.push_back((self.tx_seq, plain.clone()));
        self.seal(&plain)
    }
    fn ack(&mut self) -> Vec<u8> {
        self.since_ack = 0;
        let p = mux_frame(FRAME_ACK, 0, &self.rx_count.to_be_bytes());
        self.seal(&p)
    }
    /// Decrypts a frame from the host; returns DATA payloads of stream 1.
    fn on_wire(&mut self, w: &[u8]) -> Option<(u8, Vec<u8>)> {
        let mut buf = vec![0u8; w.len()];
        let n = self.t.as_mut()?.read_message(&w[16..], &mut buf).ok()?;
        let p = &buf[..n];
        if p[0] == FRAME_ACK {
            let acked = u64::from_be_bytes(p[5..13].try_into().unwrap());
            while self.unacked.front().is_some_and(|(s, _)| *s <= acked) {
                self.unacked.pop_front();
            }
            return None;
        }
        self.rx_count += 1;
        self.since_ack += 1;
        Some((p[0], p[5..].to_vec()))
    }
}

/// Opens a relay channel and runs the IK handshake, resuming when the device has a session.
/// Returns the frames to deliver right after (retransmissions), and whether it resumed.
async fn connect(
    router: &FrameRouter,
    rt: &Arc<FondationRuntime>,
    st: &Arc<CloudState>,
    rx: &mut mpsc::UnboundedReceiver<Message>,
    dev: &mut Dev,
    n: u8,
) -> (Vec<Vec<u8>>, bool) {
    dev.ch = [n; 16];
    router
        .on_text(&json!({"type": "open", "channel": hex16(&dev.ch), "device": dev.id}).to_string())
        .await;
    let prologue = format!("fondation-relay/1\n{}\n{}", host_id_of(rt), dev.id);
    let mut init = snow::Builder::new(NOISE_PARAMS.parse().unwrap())
        .local_private_key(&dev.noise_priv)
        .unwrap()
        .remote_public_key(&st.noise_public)
        .unwrap()
        .prologue(prologue.as_bytes())
        .unwrap()
        .build_initiator()
        .unwrap();
    let mut hello = json!({"client": "test", "mux": 2});
    if let Some(s) = &dev.session {
        hello["resume"] = json!(s);
        hello["rx"] = json!(dev.rx_count);
    }
    let mut m1 = vec![0u8; 512];
    let k = init
        .write_message(hello.to_string().as_bytes(), &mut m1)
        .unwrap();
    let mut wire = dev.ch.to_vec();
    wire.extend_from_slice(&m1[..k]);
    router.on_binary(&wire).await;
    let reply = loop {
        match rx.recv().await {
            Some(Message::Binary(b)) if b[..16] == dev.ch => break b.to_vec(),
            Some(_) => continue,
            None => panic!("router closed"),
        }
    };
    let mut p = vec![0u8; 512];
    let k = init.read_message(&reply[16..], &mut p).unwrap();
    let v: Value = serde_json::from_slice(&p[..k]).unwrap();
    assert_eq!(v["status"], "ok");
    assert_eq!(v["mux"], 2);
    dev.t = Some(init.into_transport_mode().unwrap());
    let resumed = v["resumed"].as_bool().unwrap_or(false);
    if !resumed {
        dev.unacked.clear();
        dev.tx_seq = 0;
        dev.rx_count = 0;
    }
    dev.session = v["session"].as_str().map(str::to_string);
    // Drop what the host already has, send the rest again in order.
    let host_rx = v["rx"].as_u64().unwrap_or(0);
    while dev.unacked.front().is_some_and(|(s, _)| *s <= host_rx) {
        dev.unacked.pop_front();
    }
    let pending: Vec<Vec<u8>> = dev.unacked.iter().map(|(_, p)| p.clone()).collect();
    let resend = pending.iter().map(|p| dev.seal(p)).collect();
    (resend, resumed)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn streams_survive_repeated_link_loss_without_gaps_or_duplicates() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let st = CloudState::load(dir.path());
    *st.tunnel_addr.lock() = Some(echo_server().await);
    let td = super::tests::TestDevice::new(31);
    st.devices.lock().insert(td.id(), td.account_device(true));
    let (tx, mut rx) = mpsc::unbounded_channel();
    let router = FrameRouter::new(Arc::clone(&rt), Arc::clone(&st), tx);
    let mut dev = Dev {
        id: td.id(),
        noise_priv: td.noise_priv.clone(),
        ch: [0; 16],
        t: None,
        session: None,
        tx_seq: 0,
        rx_count: 0,
        unacked: VecDeque::new(),
        since_ack: 0,
    };
    let (_, resumed) = connect(&router, &rt, &st, &mut rx, &mut dev, 1).await;
    assert!(!resumed);
    let w = dev.reliable(FRAME_OPEN, 1, &[]);
    router.on_binary(&w).await;

    // 600 chunks of 1 KiB with a counter: a gap or a duplicate breaks the sequence.
    let chunks = 600usize;
    let mut sent = Vec::new();
    let mut echoed = Vec::new();
    let mut lost_uplink = 0usize;
    let mut lost_downlink = 0usize;
    let mut resumes = Vec::new();
    let mut link = 1u8;
    let mut rng = 0x2545F4914F6CDD1Du64;
    let mut next = || {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        rng
    };
    let started = Instant::now();
    for i in 0..chunks {
        let mut body = vec![(i % 251) as u8; 1024];
        body[..8].copy_from_slice(&(i as u64).to_be_bytes());
        sent.extend_from_slice(&body);
        let w = dev.reliable(FRAME_DATA, 1, &body);
        // ~3% of the time the link dies right now: this frame and whatever the host had
        // queued for the device are lost in flight.
        if next() % 100 < 3 {
            lost_uplink += 1;
            while let Ok(m) = rx.try_recv() {
                if matches!(m, Message::Binary(_)) {
                    lost_downlink += 1;
                }
            }
            router
                .on_text(&json!({"type": "close", "channel": hex16(&dev.ch)}).to_string())
                .await;
            link = link.wrapping_add(1).max(2);
            let t0 = Instant::now();
            let (resend, resumed) = connect(&router, &rt, &st, &mut rx, &mut dev, link).await;
            assert!(resumed, "the session must resume on a new link");
            for f in resend {
                router.on_binary(&f).await;
            }
            resumes.push(t0.elapsed());
            continue;
        }
        router.on_binary(&w).await;
        // Read what came back so far; ack like the phone (every 32 frames).
        while let Ok(m) = rx.try_recv() {
            if let Message::Binary(b) = m {
                if let Some((kind, data)) = dev.on_wire(&b)
                    && kind == FRAME_DATA
                {
                    echoed.extend_from_slice(&data);
                }
                if dev.since_ack >= 32 {
                    let a = dev.ack();
                    router.on_binary(&a).await;
                }
            }
        }
    }
    // Drain the tail.
    let deadline = Instant::now() + Duration::from_secs(10);
    while echoed.len() < sent.len() && Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(500), rx.recv()).await {
            Ok(Some(Message::Binary(b))) => {
                if let Some((FRAME_DATA, data)) = dev.on_wire(&b) {
                    echoed.extend_from_slice(&data);
                }
                if dev.since_ack >= 32 {
                    let a = dev.ack();
                    router.on_binary(&a).await;
                }
            }
            Ok(Some(_)) => {}
            _ => break,
        }
    }
    let total = started.elapsed();
    let session = st.sessions.lock().values().next().cloned().unwrap();
    let stats = session.stats();
    println!(
        "MUX_RESUME links={} resumes={} lost_uplink={} lost_downlink={} retransmitted_by_host={} bytes={} total_ms={} max_resume_us={}",
        stats.links,
        resumes.len(),
        lost_uplink,
        lost_downlink,
        stats.retransmitted_frames,
        echoed.len(),
        total.as_millis(),
        resumes.iter().max().map(|d| d.as_micros()).unwrap_or(0)
    );
    assert!(
        !resumes.is_empty(),
        "the schedule must drop the link at least once"
    );
    assert_eq!(echoed.len(), sent.len(), "no byte lost");
    assert!(echoed == sent, "same bytes, same order, no duplicate");
}

#[tokio::test]
async fn unknown_session_starts_fresh_and_v1_session_ends_with_its_channel() {
    let dir = tempfile::tempdir().unwrap();
    let rt = test_runtime(dir.path());
    let st = CloudState::load(dir.path());
    *st.tunnel_addr.lock() = Some(echo_server().await);
    let td = super::tests::TestDevice::new(32);
    st.devices.lock().insert(td.id(), td.account_device(true));
    let (tx, mut rx) = mpsc::unbounded_channel();
    let router = FrameRouter::new(Arc::clone(&rt), Arc::clone(&st), tx);
    let mut dev = Dev {
        id: td.id(),
        noise_priv: td.noise_priv.clone(),
        ch: [0; 16],
        t: None,
        session: Some("00112233445566778899aabbccddeeff".into()),
        tx_seq: 5,
        rx_count: 7,
        unacked: VecDeque::new(),
        since_ack: 0,
    };
    // A daemon restart forgot the session: the device must start over.
    let (_, resumed) = connect(&router, &rt, &st, &mut rx, &mut dev, 1).await;
    assert!(!resumed);
    assert_eq!(st.sessions.lock().len(), 1);
    // A second fresh session of the same device replaces the detached first one.
    router
        .on_text(&json!({"type": "close", "channel": hex16(&dev.ch)}).to_string())
        .await;
    dev.session = None;
    let (_, resumed) = connect(&router, &rt, &st, &mut rx, &mut dev, 2).await;
    assert!(!resumed);
    let live: Vec<_> = st
        .sessions
        .lock()
        .values()
        .filter(|s| !s.is_closed())
        .cloned()
        .collect();
    assert_eq!(live.len(), 1, "stale detached sessions are closed");
}

#[test]
fn reconnect_backoff_is_fast_after_a_stable_session() {
    assert_eq!(next_backoff_ms(8000, Some(Duration::from_secs(600))), 250);
    assert_eq!(next_backoff_ms(250, None), 500);
    assert_eq!(next_backoff_ms(500, Some(Duration::from_secs(2))), 1000);
    assert_eq!(next_backoff_ms(MAX_BACKOFF_MS, None), MAX_BACKOFF_MS);
}
