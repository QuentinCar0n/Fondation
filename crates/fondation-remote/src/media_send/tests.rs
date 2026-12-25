use super::*;
use axum::body::Body;
use axum::http::{Request, header};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use tower::ServiceExt;

struct Fixture {
    _dir: tempfile::TempDir,
    base: PathBuf,
    root: PathBuf,
    rt: Arc<FondationRuntime>,
}

/// A project folder `work`, and next to it a file no agent of the project may send.
fn fixture() -> Fixture {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let root = base.join("work");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(base.join("secret.png"), png(4, 4)).unwrap();
    let id = HostIdentity::load_or_create(&base.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&base.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(base.join("assets")).unwrap());
    let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
    for command in [
        OrchestrationCommand::CreateProject {
            project_id: "p".into(),
            name: "P".into(),
            root_path: root.to_string_lossy().into_owned(),
        },
        OrchestrationCommand::CreateThread {
            thread_id: "a".into(),
            project_id: "p".into(),
            title: "Work".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    ] {
        rt.dispatch(CommandEnvelope {
            idempotency_key: uuid::Uuid::new_v4().to_string(),
            command,
        })
        .unwrap();
    }
    Fixture {
        _dir: dir,
        base,
        root,
        rt,
    }
}

/// The header of a PNG: all the daemon reads.
fn png(w: u32, h: u32) -> Vec<u8> {
    let mut b = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
    b.extend(w.to_be_bytes());
    b.extend(h.to_be_bytes());
    b.extend([8, 2, 0, 0, 0, 0, 0, 0, 0]);
    b
}

/// `ms` of a tone as a 16-bit mono WAV at 8 kHz.
#[cfg(target_os = "macos")]
fn tone(ms: usize) -> Vec<u8> {
    let data: Vec<u8> = (0..ms * 8)
        .flat_map(|i| (((i % 40) as i16 - 20) * 500).to_le_bytes())
        .collect();
    let mut b = b"RIFF".to_vec();
    b.extend((36 + data.len() as u32).to_le_bytes());
    b.extend(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
    b.extend(8000u32.to_le_bytes());
    b.extend(16000u32.to_le_bytes());
    b.extend(b"\x02\0\x10\0data");
    b.extend((data.len() as u32).to_le_bytes());
    b.extend(data);
    b
}

async fn send(f: &Fixture, mut args: Value) -> Result<Value, String> {
    args["thread_id"] = json!("a");
    call_tool(&f.rt, &args).await
}

fn items(f: &Fixture) -> Vec<(Vec<MediaFile>, Option<String>)> {
    f.rt.store
        .load_items("a", None)
        .unwrap()
        .into_iter()
        .filter_map(|i| match i.kind {
            TurnItemKind::Media { media, caption } => Some((media, caption)),
            _ => None,
        })
        .collect()
}

#[tokio::test]
async fn images_make_one_group_that_says_its_size() {
    let f = fixture();
    std::fs::write(f.root.join("one.png"), png(1200, 800)).unwrap();
    std::fs::write(f.root.join("two.txt"), png(300, 600)).unwrap();
    let files = json!([
        { "path": "one.png", "alt": "The new home", "caption": "Before" },
        { "path": f.root.join("two.txt") }
    ]);
    send(&f, json!({ "files": files, "caption": "Two drafts" }))
        .await
        .unwrap();
    let all = items(&f);
    assert_eq!(all.len(), 1);
    let (media, caption) = &all[0];
    assert_eq!(caption.as_deref(), Some("Two drafts"));
    assert_eq!((media[0].width, media[0].height), (Some(1200), Some(800)));
    assert_eq!(media[0].alt.as_deref(), Some("The new home"));
    assert_eq!(media[0].caption.as_deref(), Some("Before"));
    assert_eq!(media[1].mime, "image/png", "from the bytes, not the name");
    assert_eq!(media[1].size_bytes, png(300, 600).len() as u64);
    // The chat keeps what was sent.
    std::fs::remove_file(f.root.join("one.png")).unwrap();
    assert!(f.rt.assets.get_bytes(&media[0].hash_blake3).is_ok());
}

/// A project that holds the daemon's folder does not open it; a chat that works inside it keeps
/// its own folder.
#[test]
fn the_daemons_own_folders_are_not_opened() {
    let p = |s: &str| PathBuf::from(s);
    let reach = |roots: &[&str]| Reach {
        roots: roots.iter().map(|r| p(r)).collect(),
        private: vec![p("/home/.fondation"), p("/tmp/fondation-secrets")],
    };
    let wide = reach(&["/home", "/tmp"]);
    assert!(wide.holds(&p("/home/a.png")) && wide.holds(&p("/tmp/a.png")));
    assert!(!wide.holds(&p("/home/.fondation/assets/a.png")));
    assert!(!wide.holds(&p("/tmp/fondation-secrets/d/a.png")));
    assert!(!reach(&["/home/.fondation"]).holds(&p("/home/.fondation/a.png")));
    let inside = reach(&["/home/.fondation/worktrees/w1"]);
    assert!(inside.holds(&p("/home/.fondation/worktrees/w1/a.png")));
    assert!(!inside.holds(&p("/home/.fondation/worktrees/w2/a.png")));
}

#[tokio::test]
async fn a_path_outside_the_project_a_wrong_type_or_a_large_file_is_refused() {
    let f = fixture();
    std::os::unix::fs::symlink(f.base.join("secret.png"), f.root.join("link.png")).unwrap();
    std::os::unix::fs::symlink(&f.base, f.root.join("up")).unwrap();
    std::fs::write(f.root.join("ok.png"), png(2, 2)).unwrap();
    std::fs::write(f.root.join("page.png"), "<html><script>1</script>").unwrap();
    std::fs::write(f.root.join("clip.webm"), b"\x1a\x45\xdf\xa3....").unwrap();
    let big = File::create(f.root.join("big.png")).unwrap();
    std::io::Write::write_all(&mut &big, &png(2, 2)).unwrap();
    big.set_len(MAX_IMAGE + 1).unwrap();
    let outside = "outside the project folder";
    for (path, why) in [
        ("../secret.png".to_string(), outside),
        ("link.png".into(), outside),
        ("up/secret.png".into(), outside),
        (f.base.join("secret.png").to_string_lossy().into(), outside),
        (format!("file://{}/secret.png", f.base.display()), outside),
        ("/etc/hosts".into(), outside),
        ("missing.png".into(), "file not found"),
        (".".into(), "file not found"),
        ("page.png".into(), "not an image"),
        ("clip.webm".into(), "convert it to MP4"),
        ("big.png".into(), "the limit for image is 64 MB"),
    ] {
        let err = send(&f, json!({ "files": ["ok.png", { "path": path }] }))
            .await
            .unwrap_err();
        assert!(err.contains(why), "{path}: {err}");
    }
    assert!(
        items(&f).is_empty(),
        "nothing is sent when one file is refused"
    );
    assert!(send(&f, json!({ "files": [] })).await.is_err());
    let many: Vec<&str> = vec!["ok.png"; MAX_FILES + 1];
    assert!(send(&f, json!({ "files": many })).await.is_err());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn an_audio_file_says_its_length_and_its_loudness() {
    let f = fixture();
    std::fs::write(f.root.join("note.wav"), tone(2500)).unwrap();
    send(&f, json!({ "path": "note.wav", "caption": "Voice note" }))
        .await
        .unwrap();
    let (media, group) = &items(&f)[0];
    assert_eq!((media[0].media_type.as_str(), group), ("audio", &None));
    assert_eq!(media[0].caption.as_deref(), Some("Voice note"));
    assert_eq!(media[0].duration_ms, Some(2500));
    assert!(media[0].waveform.len() > 40 && media[0].waveform.contains(&100));
}

async fn call(
    app: &Router,
    method: &str,
    uri: &str,
    headers: &[(&str, &str)],
) -> (StatusCode, HeaderMap, Vec<u8>) {
    let mut r = Request::builder().method(method).uri(uri);
    for (k, v) in headers {
        r = r.header(*k, *v);
    }
    let res = app
        .clone()
        .oneshot(r.body(Body::empty()).unwrap())
        .await
        .unwrap();
    let (status, h) = (res.status(), res.headers().clone());
    let body = axum::body::to_bytes(res.into_body(), usize::MAX).await;
    (status, h, body.unwrap().to_vec())
}

#[tokio::test]
async fn files_are_read_by_ranges() {
    let f = fixture();
    // Longer than one chunk of the stream.
    let mut bytes = png(10, 10);
    bytes.extend((0..700_000u32).map(|i| (i % 251) as u8));
    let hash =
        f.rt.assets
            .put_bytes("a.png", "image/png", &bytes)
            .unwrap()
            .hash_blake3;
    let app = media_send_router(Arc::clone(&f.rt));
    let uri = format!("/api/media/files/{hash}/a.png");
    let len = bytes.len();

    let (status, h, body) = call(&app, "GET", &uri, &[]).await;
    assert_eq!((status, body == bytes), (StatusCode::OK, true));
    assert_eq!(h[header::CONTENT_TYPE], "image/png");
    assert_eq!(h[header::ACCEPT_RANGES], "bytes");
    assert_eq!(h[header::X_CONTENT_TYPE_OPTIONS], "nosniff");
    let etag = h[header::ETAG].to_str().unwrap().to_string();

    let (status, h, body) = call(&app, "GET", &uri, &[("range", "bytes=0-1")]).await;
    assert_eq!(
        (status, &body[..]),
        (StatusCode::PARTIAL_CONTENT, &bytes[..2])
    );
    assert_eq!(h[header::CONTENT_RANGE], format!("bytes 0-1/{len}"));
    assert_eq!(h[header::CONTENT_LENGTH], "2");
    let (_, _, body) = call(&app, "GET", &uri, &[("range", "bytes=300000-")]).await;
    assert!(body == bytes[300_000..]);
    let (_, _, body) = call(&app, "GET", &uri, &[("range", "bytes=-5")]).await;
    assert_eq!(body, bytes[len - 5..]);

    let past = format!("bytes={len}-");
    let (status, h, _) = call(&app, "GET", &uri, &[("range", &past)]).await;
    assert_eq!(status, StatusCode::RANGE_NOT_SATISFIABLE);
    assert_eq!(h[header::CONTENT_RANGE], format!("bytes */{len}"));

    let (status, h, body) = call(&app, "HEAD", &uri, &[]).await;
    assert_eq!((status, body.len()), (StatusCode::OK, 0));
    assert_eq!(h[header::CONTENT_LENGTH], len.to_string());
    let (status, _, _) = call(&app, "GET", &uri, &[("if-none-match", &etag)]).await;
    assert_eq!(status, StatusCode::NOT_MODIFIED);
    let other = [("range", "bytes=0-1"), ("if-range", "\"other\"")];
    assert_eq!(call(&app, "GET", &uri, &other).await.0, StatusCode::OK);
    let same = [("range", "bytes=0-1"), ("if-range", etag.as_str())];
    let (status, _, _) = call(&app, "GET", &uri, &same).await;
    assert_eq!(status, StatusCode::PARTIAL_CONTENT);
}

#[tokio::test]
async fn only_media_leaves_by_the_media_route() {
    let f = fixture();
    let app = media_send_router(Arc::clone(&f.rt));
    let page =
        f.rt.assets
            .put_bytes("a.html", "text/html", b"<script>1</script>")
            .unwrap()
            .hash_blake3;
    let picture = f.rt.assets.put_bytes("a", "", &png(1, 1)).unwrap();
    for uri in [
        format!("/api/media/files/{page}/a.html"),
        format!("/api/media/files/{}/a", "0".repeat(64)),
        "/api/media/files/..%2F..%2Fid.json/a".into(),
        format!("/api/media/transcripts/{page}"),
    ] {
        assert_eq!(call(&app, "GET", &uri, &[]).await.0, StatusCode::NOT_FOUND);
    }
    let uri = format!("/api/media/transcripts/{}", picture.hash_blake3);
    let (_, _, body) = call(&app, "GET", &uri, &[]).await;
    assert_eq!(body, br#"{"state":"none"}"#, "nothing starts by itself");
    let (status, _, _) = call(&app, "POST", &uri, &[]).await;
    assert_eq!(status, StatusCode::UNSUPPORTED_MEDIA_TYPE);
}

#[tokio::test]
async fn files_go_with_the_last_chat_that_shows_them() {
    let f = fixture();
    std::fs::write(f.root.join("one.png"), png(8, 8)).unwrap();
    send(&f, json!({ "files": ["one.png"] })).await.unwrap();
    let kept = items(&f)[0].0[0].hash_blake3.clone();
    let data = f.rt.store.data_dir().to_path_buf();
    let mut lost = items(&f)[0].0[0].clone();
    lost.hash_blake3 =
        f.rt.assets
            .put_bytes("x", "", &png(9, 9))
            .unwrap()
            .hash_blake3;
    remember(&data, "deleted", std::slice::from_ref(&lost));
    sweep(&f.rt);
    assert!(f.rt.assets.blob_path(&kept).exists());
    assert!(!f.rt.assets.blob_path(&lost.hash_blake3).exists());
    assert_eq!(read_sent(&data).len(), 1);
}
