//! Windows: a path that comes from a request or an agent is not opened when it names a share or a
//! device, given as it is or reached through a link of a project. Opening one makes Windows sign
//! in to the server it names.
//!
//! The host used does not exist: opening it would take seconds and end as "not found", while the
//! refusal is decided on the text, at once, and has its own answer.

use super::*;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_mcp::McpRuntimeBridge as _;
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const SHARE: &str = r"\\fondation-no-such-host\s";
const SPELLINGS: [&str; 7] = [
    r"\\fondation-no-such-host\s\x.png",
    "//fondation-no-such-host/s/x.png",
    r"\\?\UNC\fondation-no-such-host\s\x.png",
    r"\\.\UNC\fondation-no-such-host\s\x.png",
    r"\\?\GLOBALROOT\Device\Mup\fondation-no-such-host\s\x.png",
    "~///fondation-no-such-host/s/x.png",
    r"~\\\fondation-no-such-host\s\x.png",
];

struct Rig {
    _tmp: tempfile::TempDir,
    proj: PathBuf,
    rt: Arc<FondationRuntime>,
}

fn rig() -> Rig {
    let tmp = tempfile::tempdir().unwrap();
    let proj = tmp.path().join("proj");
    std::fs::create_dir(&proj).unwrap();
    let id = HostIdentity::load_or_create(&tmp.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&tmp.path().join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(tmp.path().join("assets")).unwrap());
    let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
    rt.dispatch(fondation_protocol::CommandEnvelope {
        idempotency_key: "p".into(),
        command: fondation_protocol::OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "P".into(),
            root_path: proj.display().to_string(),
        },
    })
    .unwrap();
    Rig {
        _tmp: tmp,
        proj,
        rt,
    }
}

/// Runs `f`, which must end before a look-up of the host could.
fn at_once<T>(what: &str, f: impl FnOnce() -> T) -> T {
    let t0 = Instant::now();
    let got = f();
    let took = t0.elapsed();
    assert!(took < Duration::from_millis(1500), "{what}: {took:?}");
    got
}

/// A symlink of the project to the share; false where this account may not make one.
fn link_to_share(at: &Path) -> bool {
    std::fs::create_dir_all(at.parent().unwrap()).unwrap();
    let made = std::os::windows::fs::symlink_dir(SHARE, at);
    if let Err(e) = &made {
        // Developer Mode or an administrator is needed; the CI account is one.
        fondation_platform::test_support::skip(
            fondation_platform::test_support::OnCi::Has,
            &format!("this account may not make a symlink: {e}"),
        );
    }
    made.is_ok()
}

async fn get(app: axum::Router, uri: String) -> (StatusCode, String) {
    use tower::ServiceExt;
    let req = axum::http::Request::get(uri)
        .body(axum::body::Body::empty())
        .unwrap();
    let res = app.oneshot(req).await.unwrap();
    let status = res.status();
    let body = axum::body::to_bytes(res.into_body(), usize::MAX)
        .await
        .unwrap();
    (status, String::from_utf8_lossy(&body).into_owned())
}

fn encoded(s: &str) -> String {
    s.bytes().map(|b| format!("%{b:02X}")).collect()
}

/// `/api/media` takes no token: a web page can ask for it.
#[tokio::test]
async fn media_never_opens_a_share() {
    let r = rig();
    for raw in SPELLINGS {
        for route in ["/api/media", "/api/media/meta"] {
            let t0 = Instant::now();
            let app = media::media_router(Arc::clone(&r.rt));
            let (status, body) = get(app, format!("{route}?path={}", encoded(raw))).await;
            assert_eq!(status, StatusCode::FORBIDDEN, "{raw}: {body}");
            assert!(body.contains("outside-workspace"), "{raw}: {body}");
            assert!(t0.elapsed() < Duration::from_millis(1500), "{raw}");
        }
    }
    if link_to_share(&r.proj.join("docs")) {
        let cited = r.proj.join("docs").join("x.png");
        let app = media::media_router(Arc::clone(&r.rt));
        let uri = format!("/api/media?path={}", encoded(cited.to_str().unwrap()));
        let (status, body) = get(app, uri).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
    }
}

#[test]
fn folder_routes_never_open_a_share() {
    let r = rig();
    let known = r.rt.known_folders();
    assert_eq!(known, std::slice::from_ref(&r.proj));
    let home = r.proj.parent().unwrap();
    for raw in SPELLINGS {
        at_once(raw, || {
            assert!(!browse::browse_dir(home, Some(raw), &known).exists);
            assert!(!repository_status::allowed(Path::new(raw), &known));
            let e = workspace_folder::validate_folder(raw, home, &known).unwrap_err();
            assert!(e.1.contains("cannot be used"), "{raw}: {}", e.1);
            if !raw.starts_with('~') {
                let e = speech_models::resolve_model_path(raw).unwrap_err();
                assert!(e.contains("cannot be used"), "{raw}: {e}");
                assert!(terminal_folder(&r.rt, raw).is_err(), "{raw}");
                assert!(mcp_bridge::given_root(&r.rt, raw).is_err(), "{raw}");
            }
        });
    }
    // The checkout of a schedule, where its gate script runs: the script here would pass.
    let gate = |checkout: &str| {
        let opts = schedule_options::ScheduleOptions {
            checkout_path: Some(checkout.into()),
            gate_script: "exit 0".into(),
            ..Default::default()
        };
        schedule_options::save(&r.rt.store, "s1", &opts);
        schedule_options::gate_allows(&r.rt, "s1")
    };
    at_once("gate", || assert!(!gate(SPELLINGS[0])));
    assert!(gate(r.proj.to_str().unwrap()));
    // What the user has is opened as before.
    let proj = r.proj.to_str().unwrap();
    assert!(browse::browse_dir(home, Some("~/proj"), &known).exists);
    assert!(repository_status::allowed(&r.proj, &known));
    assert!(terminal_folder(&r.rt, proj).is_ok() && terminal_folder(&r.rt, ".").is_ok());
    assert!(mcp_bridge::given_root(&r.rt, proj).is_ok());
}

/// The routes that look for known files in a project do not follow its links to a share.
#[test]
fn a_link_of_a_project_to_a_share_is_not_followed() {
    let r = rig();
    for rel in ["public", "docs", "apps", "web", r".claude\skills"] {
        if !link_to_share(&r.proj.join(rel)) {
            return;
        }
    }
    at_once("icons and skills", || {
        assert!(project_icon::find_project_icon(&r.proj).is_none());
        assert!(screens_extras::find_favicon(&r.proj).is_none());
        let empty = r.proj.join("no-home");
        assert!(
            composer::scan_catalog(&empty, Some(&r.proj))
                .skills
                .is_empty()
        );
        assert!(clone_to_machine::confined(&r.proj, "docs/.env").is_none());
        assert!(clone_to_machine::confined(&r.proj, "src/.env").is_some());
        assert!(!browse::browse_dir(&r.proj, Some("~/docs"), &[]).exists);
        assert!(!repository_status::allowed(
            &r.proj.join("docs"),
            &r.rt.known_folders()
        ));
        let git = fondation_git::GitService::default();
        assert!(git.read_file(&r.proj, "docs/x.png").is_err());
        assert!(git.write_file(&r.proj, "docs/x.png", "x").is_err());
        assert!(git.list_entries(&r.proj, "docs").is_err());
        assert!(git.first_files(&r.proj, 10).1 <= 5);
    });
}

/// The files of a repository read by a route without a token, or at the start of a thread. The
/// share is one that answers (the administrative one of this machine), so that a link followed
/// would be seen: each file holds what the reader looks for.
#[test]
fn a_file_of_a_project_behind_a_link_to_a_share_is_not_read() {
    use fondation_platform::test_support::{OnCi, skip};
    let r = rig();
    let there = r.proj.parent().unwrap().join("there");
    std::fs::create_dir(&there).unwrap();
    let layout = r#"{ "worktreeLayout": { "create": "echo hi" } }"#;
    for (name, text) in [
        ("fondation.json", layout),
        ("package.json", r#"{ "react": 1, "vite": 1 }"#),
        (".gitmodules", ""),
        ("project.yml", ""),
    ] {
        std::fs::write(there.join(name), text).unwrap();
    }
    let read = |p: &Path| {
        (
            !crate::worktree_layout::declared(p).is_empty(),
            automations_glue::project_kind(p) != fondation_automations::ProjectKind::Other,
            fondation_git::has_gitmodules(p),
        )
    };
    assert_eq!(read(&there), (true, true, true));
    let text = there.to_str().unwrap();
    let share = PathBuf::from(format!(r"\\localhost\{}$\{}", &text[..1], &text[3..]));
    if !share.is_dir() {
        return skip(OnCi::MayLack, "the administrative share cannot be read");
    }
    for name in ["fondation.json", ".gitmodules", "package.json"] {
        if let Err(e) = std::os::windows::fs::symlink_file(share.join(name), r.proj.join(name)) {
            return skip(
                OnCi::Has,
                &format!("this account may not make a symlink: {e}"),
            );
        }
    }
    assert_eq!(read(&r.proj), (false, false, false));
    std::os::windows::fs::symlink_file(share.join("project.yml"), r.proj.join("project.yml"))
        .unwrap();
    assert_eq!(read(&r.proj), (false, false, false));
}

/// An agent's tools: an upload by path, a session file, a clone's source and its parent.
#[tokio::test]
async fn agent_tools_never_open_a_share() {
    let r = rig();
    let t0 = Instant::now();
    for raw in SPELLINGS.iter().filter(|s| !s.starts_with('~')) {
        let args = json!({ "path": raw });
        let e =
            mcp_tools_attachments::call_tool(&r.rt, "fondation_attachment_prepare_upload", &args)
                .await
                .unwrap_err();
        assert!(
            e.contains("only drive paths") || e.contains("device"),
            "{raw}: {e}"
        );
        let file = json!({ "path": raw.replace(".png", ".jsonl"), "project_id": "p1" });
        let e = mcp_tools_threads::call_tool(&r.rt, "fondation_thread_import", &file)
            .await
            .unwrap_err();
        assert!(
            e.contains("cannot read") && !e.contains("os error"),
            "{raw}: {e}"
        );
    }
    // The browser's upload: the roots are those of the thread.
    for raw in SPELLINGS {
        let e = fondation_browser::page::confine_upload_paths(
            &[raw.to_string()],
            std::slice::from_ref(&r.proj),
        )
        .unwrap_err();
        assert!(e.starts_with("Only files of this thread"), "{raw}: {e}");
    }
    let bridge = mcp_bridge::RuntimeMcpBridge {
        rt: Arc::clone(&r.rt),
    };
    let args = json!({ "name": "S", "root_path": SHARE });
    let e = bridge
        .call_tool("fondation_project_create", args)
        .await
        .unwrap_err();
    assert!(e.contains("only drive paths"), "{e}");
    assert_eq!(r.rt.known_folders(), std::slice::from_ref(&r.proj));
    let parent = r.proj.to_str().unwrap();
    for (url, parent) in [
        (r"\\fondation-no-such-host\s\repo", parent),
        ("//fondation-no-such-host/s/repo", parent),
        ("file://fondation-no-such-host/s/repo", parent),
        ("file:////fondation-no-such-host/s/repo", parent),
        (
            "https://example.invalid/a/repo",
            r"\\fondation-no-such-host\s",
        ),
    ] {
        let args = json!({ "url": url, "parent": parent });
        let e = mcp_tools_threads::call_tool(&r.rt, "fondation_project_clone", &args)
            .await
            .unwrap_err();
        assert!(e.contains("only drive paths"), "{url} in {parent}: {e}");
    }
    assert!(t0.elapsed() < Duration::from_secs(3), "{:?}", t0.elapsed());
}

/// A folder name is one name: neither a climb nor another drive, in the background clone and in
/// the clone of a handed-off thread; and the clone of a Windows folder is named after it.
#[tokio::test]
async fn clone_names_stay_in_their_parent() {
    let r = rig();
    let parent = r.proj.to_str().unwrap();
    for name in [r"..\..\x", "C:x", r"a\b", "x:y"] {
        let args = json!({ "url": "https://example.invalid/a/b", "parent": parent, "name": name });
        let e = mcp_tools_threads::call_tool(&r.rt, "fondation_project_clone", &args)
            .await
            .unwrap_err();
        assert!(e.contains("invalid folder name"), "{name}: {e}");
    }
    let named = |url: &str| thread_handoff::clone_folder_name(url, "fallback");
    assert_eq!(named(r"https://x.dev/a\..\..\evil").as_deref(), Ok("evil"));
    assert_eq!(named(r"C:\src\app").as_deref(), Ok("app"));
    assert_eq!(named("https://x.dev/a/..").as_deref(), Ok("fallback"));
    assert!(thread_handoff::clone_folder_name("..", r"..\x").is_err());
    let source = r.proj.parent().unwrap().join("source");
    std::fs::create_dir(&source).unwrap();
    let args = json!({ "url": source.to_str().unwrap(), "parent": parent });
    let got = mcp_tools_threads::call_tool(&r.rt, "fondation_project_clone", &args)
        .await
        .unwrap();
    let root = got["project"]["root_path"].as_str().unwrap();
    assert!(root.ends_with(r"proj\source"), "{root}");
}
