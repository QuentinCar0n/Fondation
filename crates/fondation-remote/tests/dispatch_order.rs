//! Events reach subscribers in commit order even when commands are dispatched concurrently.
//! Before, `dispatch` published after releasing its lock, so two concurrent commits could arrive
//! as seq 11 then 10, and a client that drops `seq <= last` as a duplicate lost event 10.

use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use fondation_providers::ProviderRegistry;
use fondation_remote::FondationRuntime;
use fondation_store::FondationStore;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_dispatches_publish_in_strict_seq_order() {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
    let mut rx = rt.events_tx.subscribe();

    const WORKERS: usize = 8;
    const PER_WORKER: usize = 40;
    let mut tasks = Vec::new();
    for w in 0..WORKERS {
        let rt = Arc::clone(&rt);
        tasks.push(tokio::task::spawn_blocking(move || {
            for i in 0..PER_WORKER {
                rt.dispatch(CommandEnvelope {
                    idempotency_key: format!("order_{w}_{i}"),
                    command: OrchestrationCommand::CreateProject {
                        project_id: format!("p_{w}_{i}"),
                        name: format!("Project {w} {i}"),
                        root_path: format!("/tmp/order/{w}/{i}"),
                    },
                })
                .unwrap();
            }
        }));
    }
    for t in tasks {
        t.await.unwrap();
    }

    let mut seqs = Vec::new();
    while let Ok((seq, _)) = rx.try_recv() {
        seqs.push(seq);
    }
    assert!(seqs.len() >= WORKERS * PER_WORKER, "got {}", seqs.len());
    assert!(
        seqs.windows(2).all(|w| w[0] < w[1]),
        "events out of commit order: {seqs:?}"
    );
}
