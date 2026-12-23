//! The live views on real sockets, against a scripted server: what the state machines of
//! `logic::viewer` cannot show alone (order, reconnection, the end with the screen).

mod support;

use std::sync::{Arc, Mutex};

use axum::extract::RawQuery;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use fondation_client_core::FondationClient;
use fondation_client_core::logic::desktop::input::DesktopCommand;
use fondation_client_core::logic::desktop::packets::{DesktopFormat, DesktopFrame};
use fondation_client_core::logic::desktop::session::{
    DesktopEndKind, DesktopObserver, DesktopOptions, DesktopState, DesktopStream, DesktopView,
};
use fondation_client_core::logic::viewer::ViewPoint;
use support::rig::{new_client, until};

/// What the server saw, in order.
type Log = Arc<Mutex<Vec<String>>>;

async fn attached<F, Fut>(
    path: &str,
    log: Log,
    talk: F,
) -> (Arc<FondationClient>, tempfile::TempDir)
where
    F: Fn(WebSocket, Log) -> Fut + Clone + Send + Sync + 'static,
    Fut: Future<Output = ()> + Send + 'static,
{
    let app = axum::Router::new().route(
        path,
        axum::routing::get(move |RawQuery(q): RawQuery, ws: WebSocketUpgrade| {
            let (log, talk) = (log.clone(), talk.clone());
            async move {
                log.lock()
                    .unwrap()
                    .push(format!("open {}", q.unwrap_or_default()));
                ws.on_upgrade(move |ws| talk(ws, log))
            }
        }),
    );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    let dir = tempfile::tempdir().unwrap();
    let (client, ..) = new_client(dir.path());
    let _ = client.attach(url, None).await;
    (client, dir)
}

#[derive(Default)]
struct Screen {
    seen: Mutex<Vec<String>>,
    stream: Mutex<Option<Arc<DesktopStream>>>,
}
impl Screen {
    fn say(&self, what: impl Into<String>) {
        self.seen.lock().unwrap().push(what.into());
    }
}
impl DesktopObserver for Screen {
    fn on_view(&self, v: DesktopView) {
        self.say(match v.state {
            DesktopState::Ended { end } => format!("{:?}", end.kind),
            s => format!("{s:?} video={}", v.has_video),
        });
    }
    fn on_format(&self, f: DesktopFormat) {
        self.say(format!("format {}", f.width));
    }
    fn on_frame(&self, f: DesktopFrame) {
        self.say(format!("frame {}", f.capture_time_us));
        // An app may call back from its observer.
        if let Some(s) = self.stream.lock().unwrap().as_ref() {
            s.send(vec![DesktopCommand::Text {
                text: "typed".into(),
            }]);
        }
    }
    fn on_cursor(&self, _: ViewPoint) {}
    fn on_proof_needed(&self) {}
}

fn frame(time: u8) -> Message {
    Message::Binary(vec![2, 1, 0, 0, 0, 0, 0, 0, 0, time, 0, 0, 0, 1, 9].into())
}

/// Goes live, shows two pictures and drops the link: twice, then says it is stopped.
async fn desktop(mut ws: WebSocket, log: Log) {
    let opened = {
        let log = log.lock().unwrap();
        log.iter().filter(|l| l.starts_with("open")).count()
    };
    let state = |s: &str| Message::Text(format!(r#"{{"type":"state","state":"{s}"}}"#).into());
    if opened == 3 {
        let _ = ws.send(state("stopped")).await;
        while ws.recv().await.is_some_and(|m| m.is_ok()) {}
        log.lock().unwrap().push("left".into());
        return;
    }
    let _ = ws.send(state("live")).await;
    let format = vec![1, 1, 0, 8, 0, 8, 2, 0, 1, 1, 0, 1, 2];
    let _ = ws.send(Message::Binary(format.into())).await;
    let _ = ws.send(frame(1)).await;
    let _ = ws.send(frame(2)).await;
    while let Some(Ok(m)) = ws.recv().await {
        if let Message::Text(t) = m {
            if t.contains("typed") {
                return; // no close frame: a cut
            }
            log.lock().unwrap().push(t.to_string());
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_desktop_session_survives_cuts_and_ends_with_the_machine() {
    let log = Log::default();
    let (client, _dir) = attached("/api/desktop/stream", log.clone(), desktop).await;
    let screen = Arc::new(Screen::default());
    let options = DesktopOptions {
        device: "Pixel & co".into(),
        hevc: false,
        needs_proof: false,
    };
    let stream = Arc::new(DesktopStream::new(client, options, screen.clone()));
    *screen.stream.lock().unwrap() = Some(stream.clone());
    stream.start();
    until("the end", || {
        screen.seen.lock().unwrap().last().map(String::as_str) == Some("Stopped")
    })
    .await;
    until("the socket is closed", || {
        log.lock().unwrap().last().map(String::as_str) == Some("left")
    })
    .await;
    let seen = screen.seen.lock().unwrap().clone();
    let wanted = [
        // The view the app starts with is "Connecting": it is not said.
        "Live video=false",
        "format 8",
        "Live video=false", // now with its size
        "frame 1",
        "Live video=true",
        "frame 2",
        "Connecting video=false",
        "Live video=false",
        "format 8",
        "frame 1",
        "Live video=true",
        "frame 2",
        "Connecting video=false",
        "Stopped",
    ];
    assert_eq!(seen, wanted);
    let log = log.lock().unwrap().clone();
    assert_eq!(log[0], "open device=Pixel+%26+co&codec=h264");
    assert!(
        log.iter().any(|l| l.contains(r#""type":"ping""#)),
        "{log:?}"
    );
    assert!(log.contains(&r#"{"type":"keyframe"}"#.to_string()));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_machine_without_remote_desktop_ends_the_session() {
    let (client, _dir) = attached("/api/other", Log::default(), desktop).await;
    let screen = Arc::new(Screen::default());
    let options = DesktopOptions {
        device: "x".into(),
        hevc: true,
        needs_proof: false,
    };
    let stream = DesktopStream::new(client, options, screen.clone());
    stream.start();
    until("the end", || !screen.seen.lock().unwrap().is_empty()).await;
    let DesktopState::Ended { end } = stream.view().state else {
        panic!()
    };
    assert_eq!(end.kind, DesktopEndKind::ConnectionLost);
    assert_eq!(end.message, "Could not reach remote desktop on the Mac.");
}
