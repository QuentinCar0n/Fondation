//! The live views on real sockets, against a scripted server: what the state machines of
//! `logic::viewer` cannot show alone (order, reconnection, the end with the screen).

mod support;

use std::sync::{Arc, Mutex};

use axum::extract::RawQuery;
use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use fondation_client_core::FondationClient;
use fondation_client_core::logic::desktop::input::DesktopCommand;
use fondation_client_core::logic::desktop::packets::{DesktopFormat, DesktopFrame};
use fondation_client_core::logic::desktop::session::{
    DesktopEndKind, DesktopObserver, DesktopOptions, DesktopState, DesktopStream, DesktopView,
};
use fondation_client_core::logic::devices::screen::{
    DeviceScreen, DeviceScreenObserver, DeviceScreenOptions, DeviceScreenView,
};
use fondation_client_core::logic::devices::video::DeviceProfile;
use fondation_client_core::logic::preview::stream::{
    PreviewObserver, PreviewOptions, PreviewStream, PreviewView,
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
    // This daemon did not say its system.
    assert_eq!(
        end.message,
        "Could not reach remote desktop on the computer."
    );
}

#[derive(Default)]
struct Device(Mutex<Vec<String>>);
impl DeviceScreenObserver for Device {
    fn on_view(&self, v: DeviceScreenView) {
        let live = v.live_video;
        self.0
            .lock()
            .unwrap()
            .push(format!("live={live} {:?}", v.reason));
    }
    fn on_format(&self, f: DesktopFormat) {
        self.0.lock().unwrap().push(format!("format {}", f.width));
    }
    fn on_frame(&self, _: DesktopFrame) {
        self.0.lock().unwrap().push("frame".into());
    }
    fn on_picture(&self, data: Vec<u8>) {
        self.0.lock().unwrap().push(format!("picture {}", data[0]));
    }
}

/// Pictures show first, stop while the video runs, and come back when it ends.
#[tokio::test(flavor = "multi_thread")]
async fn a_device_shows_pictures_until_the_video_runs() {
    use axum::http::{HeaderMap, StatusCode};
    let asked = Arc::new(Mutex::new(Vec::<String>::new()));
    let (asks, video) = (asked.clone(), Arc::new(Mutex::new(0)));
    let picture = move |RawQuery(q): RawQuery| {
        let asks = asks.clone();
        async move {
            let q = q.unwrap_or_default();
            let known = q.contains("since=t1");
            asks.lock().unwrap().push(q);
            if known {
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                return (StatusCode::NOT_MODIFIED, HeaderMap::new(), vec![]);
            }
            let mut h = HeaderMap::new();
            h.insert("etag", "\"t1\"".parse().unwrap());
            (StatusCode::OK, h, vec![7u8, 7])
        }
    };
    let stream = move |ws: WebSocketUpgrade| {
        let video = video.clone();
        async move {
            ws.on_upgrade(move |mut ws: WebSocket| async move {
                let first = {
                    let mut n = video.lock().unwrap();
                    *n += 1;
                    *n == 1
                };
                if !first {
                    let off = r#"{"type":"unavailable","reason":"asleep"}"#;
                    let _ = ws.send(Message::Text(off.into())).await;
                    // Closed once it was read: a cut at once may take the last words with it.
                    let left = async { while ws.recv().await.is_some_and(|m| m.is_ok()) {} };
                    let _ = tokio::time::timeout(std::time::Duration::from_millis(500), left).await;
                    return;
                }
                tokio::time::sleep(std::time::Duration::from_millis(300)).await;
                let format = vec![1u8, 0, 4, 0, 9, 2, 0, 1, 7, 0, 1, 8];
                let _ = ws.send(Message::Binary(format.into())).await;
                let _ = ws.send(frame(1)).await;
                tokio::time::sleep(std::time::Duration::from_millis(900)).await;
            })
        }
    };
    let app = axum::Router::new()
        .route("/api/devices/A/frame", axum::routing::get(picture))
        .route("/api/devices/A/stream", axum::routing::get(stream));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    let dir = tempfile::tempdir().unwrap();
    let (client, ..) = new_client(dir.path());
    let _ = client.attach(url, None).await;
    let seen = Arc::new(Device::default());
    let options = DeviceScreenOptions {
        device_id: "A".into(),
        platform: "ios".into(),
        profile: DeviceProfile::Focus,
        relay: false,
    };
    let screen = DeviceScreen::new(client, options, seen.clone());
    screen.start();
    until("the video ends for good", || {
        let seen = seen.0.lock().unwrap();
        seen.contains(&"live=false Some(\"asleep\")".to_string())
    })
    .await;
    let list = seen.0.lock().unwrap().clone();
    let at = |what: &str| list.iter().position(|l| l == what).unwrap_or(usize::MAX);
    assert!(at("picture 7") < at("frame"), "{list:?}");
    assert_eq!(list.iter().filter(|l| *l == "picture 7").count(), 1);
    let before = asked.lock().unwrap().len();
    until("the pictures are back", || {
        asked.lock().unwrap().len() > before + 1
    })
    .await;
    screen.stop();
    let asked = asked.lock().unwrap().clone();
    assert_eq!(asked[0], "waitMs=400");
    assert_eq!(asked[1], "waitMs=400&since=t1");
    assert_eq!(asked.last().unwrap(), "waitMs=1500&since=t1");
}

#[derive(Default)]
struct Page(Mutex<Vec<PreviewView>>, Mutex<usize>);
impl PreviewObserver for Page {
    fn on_view(&self, v: PreviewView) {
        self.0.lock().unwrap().push(v);
    }
    fn on_frame(&self, _: Vec<u8>) {
        *self.1.lock().unwrap() += 1;
    }
}

async fn page(mut ws: WebSocket, log: Log) {
    let say = |s: &str| Message::Text(s.to_string().into());
    let _ = ws.send(Message::Binary(vec![0xFF, 0xD8].into())).await;
    let _ = ws
        .send(say(
            r#"{"type":"control","canOperate":true,"controller":"agent"}"#,
        ))
        .await;
    while let Some(Ok(m)) = ws.recv().await {
        let Message::Text(t) = m else { continue };
        log.lock().unwrap().push(t.to_string());
        if t.contains("takeControl") {
            let _ = ws
                .send(say(
                    r#"{"type":"control","canOperate":true,"controller":"you"}"#,
                ))
                .await;
        }
        if t.contains("navigate") {
            let gone = CloseFrame {
                code: 4404,
                reason: "".into(),
            };
            let _ = ws.send(Message::Close(Some(gone))).await;
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_tab_of_the_machine_is_driven_from_here() {
    let log = Log::default();
    let (client, _dir) = attached("/api/preview-stream/ws", log.clone(), page).await;
    let seen = Arc::new(Page::default());
    let options = PreviewOptions {
        thread_id: "t".into(),
        tab_id: "b".into(),
        viewer_id: "win:1".into(),
    };
    let stream = PreviewStream::new(client, options, seen.clone());
    stream.start(800, 600);
    until("the agent drives", || stream.view().controller.is_some()).await;
    stream.navigate("https://a.b".into());
    until("the tab is closed", || stream.view().gone).await;
    assert_eq!(*seen.1.lock().unwrap(), 1);
    let log = log.lock().unwrap().clone();
    assert_eq!(
        log,
        [
            "open threadId=t&tabId=b&maxWidth=800&maxHeight=600&viewer=win%3A1",
            r#"{"type":"ack"}"#,
            r#"{"type":"takeControl"}"#,
            r#"{"type":"navigate","url":"https://a.b"}"#,
        ]
    );
}
