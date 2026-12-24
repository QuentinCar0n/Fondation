//! From the first message of a new chat to its title (#22), through the real path of the daemon:
//! `SendTurn`, the title hook, the title command (a fake CLI, a shell script) and the rename.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    AssetRef, CommandEnvelope, InteractionMode, OrchestrationCommand, ProviderInstanceConfig,
    RuntimeMode,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::FondationRuntime;
use fondation_store::FondationStore;
use serde_json::json;

struct Bench {
    dir: tempfile::TempDir,
    rt: Arc<FondationRuntime>,
}

/// A fake CLI of the bench: `script` runs with its prompt already read into `$DIR/prompt`.
struct Cli<'a> {
    id: &'a str,
    kind: &'a str,
    args: &'a [&'a str],
    script: &'a str,
}

impl Bench {
    /// A daemon whose chats run on the replay agent and whose titles come from `script`, the
    /// body of a fake `claude` that has read its prompt into `$DIR/prompt`. Any other call of
    /// the daemon to that CLI fails.
    fn new(script: &str) -> Self {
        let cli = Cli {
            id: "titles",
            kind: "claude",
            args: &[],
            script,
        };
        Self::with(&[cli], json!({ "instance_id": "titles" }))
    }

    /// A daemon with these signed-in CLIs and this "Title generation model" setting. Every
    /// script is written before the daemon starts: Linux refuses to run a file still open.
    fn with(clis: &[Cli], setting: serde_json::Value) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        for c in clis {
            let cli = dir.path().join(format!("fake-{}", c.id));
            let only = match c.kind {
                "claude" => "*'conversation titles'*",
                _ => "exec*title.txt*",
            };
            let body = format!(
                "#!/bin/sh\nDIR='{}'\ncase \"$*\" in {only}) ;; *) exit 1 ;; esac\n\
                 cat > \"$DIR/prompt\"\n{}\n",
                dir.path().display(),
                c.script
            );
            std::fs::write(&cli, body).unwrap();
            std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
            store
                .upsert_provider_config(
                    &ProviderInstanceConfig {
                        instance_id: c.id.into(),
                        label: c.id.into(),
                        driver_kind: c.kind.into(),
                        binary_path: Some(cli.display().to_string()),
                        args: c.args.iter().map(|a| a.to_string()).collect(),
                        default_model: None,
                        enabled: true,
                        appearance: Default::default(),
                    },
                    1,
                )
                .unwrap();
        }
        store.put_kv("text_generation_model", &setting, 1).unwrap();
        let reg = Arc::new(ProviderRegistry::default());
        reg.register(Arc::new(ReplayAdapter::new("replay")));
        let rt = FondationRuntime::new(id, store, assets, reg, 0);
        let bench = Self { dir, rt };
        let root = bench.path("proj");
        std::fs::create_dir_all(&root).unwrap();
        bench.dispatch(OrchestrationCommand::CreateProject {
            project_id: "p".into(),
            name: "P".into(),
            root_path: root.display().to_string(),
        });
        bench
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    fn dispatch(&self, command: OrchestrationCommand) {
        self.rt
            .dispatch(CommandEnvelope {
                idempotency_key: uuid::Uuid::now_v7().to_string(),
                command,
            })
            .unwrap();
    }

    fn chat(&self, id: &str, title: &str) {
        self.chat_on(id, title, "replay");
    }

    fn chat_on(&self, id: &str, title: &str, provider: &str) {
        self.dispatch(OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: "p".into(),
            title: title.into(),
            provider_instance_id: provider.into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        });
    }

    fn send(&self, id: &str, text: &str, files: &[&str]) {
        self.dispatch(OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: id.into(),
            run_id: format!("run_{id}"),
            text: text.into(),
            attachments: files
                .iter()
                .map(|f| AssetRef {
                    hash_blake3: "0".repeat(64),
                    filename: (*f).into(),
                    mime: "application/pdf".into(),
                    size_bytes: 3,
                })
                .collect(),
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        });
    }

    fn rename(&self, id: &str, title: &str) {
        self.dispatch(OrchestrationCommand::UpdateThread {
            thread_id: id.into(),
            title: Some(title.into()),
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: None,
        });
    }

    fn title(&self, id: &str) -> String {
        self.rt.store.load_orchestrator_state().unwrap().threads[id]
            .title
            .clone()
    }

    async fn wait_title(&self, id: &str, want: &str) {
        for _ in 0..200 {
            if self.title(id) == want {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert_eq!(self.title(id), want);
    }
}

async fn wait_file(path: &Path) {
    for _ in 0..200 {
        if path.exists() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("{} never appeared", path.display());
}

const ANSWER: &str =
    r#"echo '{"type":"result","is_error":false,"result":"Repair the login page"}'"#;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_first_message_renames_the_chat() {
    let b = Bench::new(ANSWER);
    // The title each app gives a chat it creates empty, and the one from the message itself.
    for (id, title) in [
        ("t_fr", "Nouveau chat"),
        ("t_en", "New chat"),
        ("t_thread", "New thread"),
        ("t_seed", "Please fix the login"),
    ] {
        b.chat(id, title);
        b.send(id, "Please fix the login page of the site", &[]);
        b.wait_title(id, "Repair the login page").await;
    }
    let prompt = std::fs::read_to_string(b.path("prompt")).unwrap();
    assert!(prompt.contains("Please fix the login page of the site"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_first_message_with_only_files_is_titled_by_the_file() {
    // The model does not answer: the name of the file is the title that stays.
    let b = Bench::new("exit 1");
    b.chat("t_one", "1 attachment");
    b.send("t_one", "", &["Quarterly report.pdf"]);
    b.wait_title("t_one", "Quarterly report.pdf").await;
    b.chat("t_many", "Nouveau chat");
    b.send("t_many", "  \n", &["plan.pdf", "notes.txt", "photo.png"]);
    b.wait_title("t_many", "plan.pdf and 2 more").await;
    // A name the user gave stays, whatever it looks like.
    b.chat("t_mine", "Nouveau chat");
    b.rename("t_mine", "1 attachment");
    b.send("t_mine", "", &["plan.pdf"]);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(b.title("t_mine"), "1 attachment");
}

/// A photo alone says nothing: the model names the chat once the agent has answered.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_that_starts_with_a_photo_is_named_after_the_first_reply() {
    let b = Bench::new(ANSWER);
    b.chat("t", "1 attachment");
    b.send("t", "", &["Photo1.jpg"]);
    b.wait_title("t", "Repair the login page").await;
    let prompt = std::fs::read_to_string(b.path("prompt")).unwrap();
    assert!(prompt.contains("Photo1.jpg"), "{prompt}");
    assert!(prompt.contains("<assistant_reply>"), "{prompt}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_photo_chat_renamed_by_hand_keeps_its_name() {
    let b = Bench::new(&format!(
        "while [ ! -f \"$DIR/go\" ]; do sleep 0.05; done\n{ANSWER}\ntouch \"$DIR/done\""
    ));
    b.chat("t", "1 attachment");
    b.send("t", "", &["Photo1.jpg"]);
    wait_file(&b.path("prompt")).await;
    b.rename("t", "My own name");
    std::fs::write(b.path("go"), "").unwrap();
    wait_file(&b.path("done")).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(b.title("t"), "My own name");
}

/// The Mac sends one prompt to several models and names each chat "<start> (<model>)".
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_of_the_model_picker_keeps_the_name_of_its_model() {
    let b = Bench::new(ANSWER);
    b.chat("t", "Please fix the login (GLM 5.3 (free))");
    b.send("t", "Please fix the login page of the site", &[]);
    b.wait_title("t", "Repair the login page (GLM 5.3 (free))")
        .await;
}

const CODEX_ANSWER: &str = r#"while [ $# -gt 0 ]; do [ "$1" = -o ] && OUT="$2"; shift; done
echo "Repair the login page" > "$OUT""#;

/// The chat's agent cannot write a title, and the first account that could is signed out.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_of_another_agent_tries_every_account_that_writes_titles() {
    let b = Bench::with(
        &[
            Cli {
                id: "claude-default",
                kind: "claude",
                args: &[],
                script: "echo 'Not logged in' >&2; exit 1",
            },
            Cli {
                id: "codex-work",
                kind: "codex",
                args: &[],
                script: CODEX_ANSWER,
            },
        ],
        json!({}),
    );
    b.chat("t", "New chat");
    b.send("t", "Please fix the login page of the site", &[]);
    b.wait_title("t", "Repair the login page").await;
}

/// A chat on a second Codex account: its own account, a small model, none of the person's
/// configuration (large model, high effort, MCP servers).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_codex_title_runs_on_the_account_of_the_chat_with_a_small_model() {
    let script = format!("echo \"$CODEX_HOME $*\" > \"$DIR/call\"\n{CODEX_ANSWER}");
    let b = Bench::with(
        &[Cli {
            id: "codex-work",
            kind: "codex",
            args: &["CODEX_HOME=/tmp/fd-codex-work"],
            script: &script,
        }],
        json!({}),
    );
    b.chat_on("t", "New chat", "codex-work");
    b.send("t", "Please fix the login page of the site", &[]);
    b.wait_title("t", "Repair the login page").await;
    let call = std::fs::read_to_string(b.path("call")).unwrap();
    assert!(call.starts_with("/tmp/fd-codex-work exec"), "{call}");
    assert!(call.contains("-m gpt-6-luna"), "{call}");
    assert!(call.contains("model_reasoning_effort=\"low\""), "{call}");
    assert!(call.contains("--ignore-user-config"), "{call}");
}

/// The account has no small model, or its provider lives in the configuration the first call
/// skips: the title comes from the model of the person, as before.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_codex_account_without_the_small_model_still_writes_a_title() {
    let script = format!(
        "case \"$*\" in *ignore-user-config*) echo 'model is not supported' >&2; exit 1 ;; esac\n\
         {CODEX_ANSWER}"
    );
    let b = Bench::with(
        &[Cli {
            id: "codex-work",
            kind: "codex",
            args: &[],
            script: &script,
        }],
        json!({}),
    );
    b.chat_on("t", "New chat", "codex-work");
    b.send("t", "Please fix the login page of the site", &[]);
    b.wait_title("t", "Repair the login page").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_rename_during_the_title_call_wins() {
    let b = Bench::new(&format!(
        "while [ ! -f \"$DIR/go\" ]; do sleep 0.05; done\n{ANSWER}\ntouch \"$DIR/done\""
    ));
    b.chat("t", "Nouveau chat");
    b.send("t", "Please fix the login page of the site", &[]);
    wait_file(&b.path("prompt")).await;
    b.rename("t", "My own name");
    std::fs::write(b.path("go"), "").unwrap();
    wait_file(&b.path("done")).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(b.title("t"), "My own name");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_failed_title_call_leaves_the_first_line() {
    let b = Bench::new("echo 'Not logged in' >&2; exit 1");
    for (id, title) in [("t_fr", "Nouveau chat"), ("t_en", "New chat")] {
        b.chat(id, title);
        b.send(id, "Fix the login page\nand the footer", &[]);
        b.wait_title(id, "Fix the login page").await;
    }
}

/// A chat whose own account is signed out: its message is not sent to another account.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_message_of_a_chat_goes_to_no_other_account() {
    let b = Bench::with(
        &[
            Cli {
                id: "claude-work",
                kind: "claude",
                args: &[],
                script: "touch \"$DIR/asked\"; exit 1",
            },
            Cli {
                id: "codex-home",
                kind: "codex",
                args: &[],
                script: &format!("touch \"$DIR/leaked\"\n{CODEX_ANSWER}"),
            },
        ],
        json!({}),
    );
    b.chat_on("t", "New chat", "claude-work");
    b.send("t", "Please fix the login page of the site", &[]);
    wait_file(&b.path("asked")).await;
    b.wait_title("t", "Please fix the login page of the site")
        .await;
    assert!(!b.path("leaked").exists());
}
