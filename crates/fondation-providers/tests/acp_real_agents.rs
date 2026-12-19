//! Live probe of the ACP agents installed on this machine (OpenCode, Gemini CLI). Ignored by
//! default: run `cargo test -p fondation-providers --test acp_real_agents -- --ignored --nocapture`.

use fondation_providers::acp_models::{ProbeOutcome, descriptors, probe_outcome};

async fn show(command: &str, args: &[&str]) {
    let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
    let dir = std::env::temp_dir().join("fondation-acp-real");
    let _ = std::fs::create_dir_all(&dir);
    let started = std::time::Instant::now();
    let out = probe_outcome(command, &args, &dir).await;
    let secs = started.elapsed().as_secs_f32();
    match out {
        ProbeOutcome::Session(Some(c)) => {
            println!(
                "{command}: {} models in {secs:.1}s, current {:?}",
                c.models.len(),
                c.current
            );
            for d in descriptors(&c, &[]) {
                println!(
                    "  {:<48} {:<34} {}",
                    d.id,
                    d.label,
                    d.upstream.unwrap_or_default()
                );
            }
        }
        other => println!("{command}: {other:?} in {secs:.1}s"),
    }
}

#[tokio::test]
#[ignore = "needs the real opencode and gemini CLIs"]
async fn installed_agents_list_their_models() {
    show("opencode", &["acp"]).await;
    show("gemini", &["--acp"]).await;
}
