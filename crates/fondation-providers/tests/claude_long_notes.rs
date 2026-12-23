//! A bot's memory file goes into the notes of each of its turns. With 40 KB of it the turn still
//! starts and the CLI gets every character: on Windows, whose command lines hold 32,767 units
//! (8,191 through cmd.exe), long notes go through a private file that is gone after the turn.

use std::path::Path;
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::agent_process::test_support::{Launcher, install_script_fake_as};
use fondation_providers::{
    ClaudeCliAdapter, ProviderAdapter, ProviderEvent, SessionMcp, TurnRequest,
};

/// Writes the notes it got to `notes.txt` and where they came from to `source.txt`.
const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys
opt = "--append-system-prompt"
notes, source = "", ""
for a in sys.argv:
    if a.startswith(opt + "="):
        notes = a[len(opt) + 1:]
    elif a.startswith(opt + "-file="):
        source = a[len(opt) + 6:]
        notes = open(source, encoding="utf-8", newline="").read()
open("notes.txt", "w", encoding="utf-8", newline="").write(notes)
open("source.txt", "w", encoding="utf-8").write(source)
sys.stdin.readline()
print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "session_id": "sid", "result": "ok"}))
"#;

async fn turn(dir: &Path, launcher: Launcher, notes: Vec<String>) -> (String, String) {
    let bin = dir.join("claude");
    std::fs::write(&bin, FAKE_CLAUDE).unwrap();
    install_script_fake_as(&bin, launcher);
    let adapter = ClaudeCliAdapter::new("claude-default", Some(bin));
    let (tx, mut rx) = fondation_providers::event_channel();
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "hello".into(),
        model_id: Some("claude-haiku-5-5".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: SessionMcp {
            servers: vec![],
            notes,
        },
        handoff_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
        memory_context: None,
    };
    tokio::time::timeout(Duration::from_secs(30), adapter.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn starts");
    let mut completed = false;
    while let Ok(e) = rx.try_recv() {
        match e {
            ProviderEvent::TurnCompleted { .. } => completed = true,
            ProviderEvent::TurnFailed { message, .. } => panic!("{launcher:?}: {message}"),
            _ => {}
        }
    }
    assert!(completed, "{launcher:?}");
    let read = |f: &str| std::fs::read_to_string(dir.join(f)).unwrap();
    (read("notes.txt"), read("source.txt"))
}

#[tokio::test]
async fn forty_kilobytes_of_notes_reach_the_cli() {
    let memory = "Zoé préfère le thé, « pas » le \"café\" à 7 h.\n".repeat(850);
    assert!(memory.len() > 40_000);
    let notes = vec!["Tu es Ada.".to_string(), memory, "Fin.".to_string()];
    for launcher in [Launcher::NpmShim, Launcher::PlainCmd] {
        let dir = tempfile::tempdir().unwrap();
        let (got, source) = turn(dir.path(), launcher, notes.clone()).await;
        assert!(
            got == notes.join("\n\n"),
            "{launcher:?}: {} bytes",
            got.len()
        );
        assert_eq!(!source.is_empty(), cfg!(windows), "{launcher:?}");
        assert!(source.is_empty() || !Path::new(&source).exists());
    }
}

/// Short notes stay on the command line, as before, but for cmd.exe: it cannot be given a line
/// break, which two notes always have.
#[tokio::test]
async fn short_notes_are_an_argument_except_through_cmd() {
    let notes = vec!["Tu es Zoé, 100 %.".to_string(), "Deux\nlignes.".to_string()];
    for launcher in [Launcher::NpmShim, Launcher::PlainCmd] {
        let dir = tempfile::tempdir().unwrap();
        let (got, source) = turn(dir.path(), launcher, notes.clone()).await;
        assert_eq!(got, notes.join("\n\n"), "{launcher:?}");
        let through_cmd = cfg!(windows) && launcher == Launcher::PlainCmd;
        assert_eq!(!source.is_empty(), through_cmd, "{launcher:?}");
        assert!(source.is_empty() || !Path::new(&source).exists());
    }
}
