//! `/longturn N` of the replay agent: one streamed line per half second for N seconds. Restart tests stop the
//! daemon in the middle of it.

use fondation_protocol::{TurnItem, TurnItemKind};
use tokio::sync::mpsc;

use super::StopGuard;
use crate::{ProviderEvent, TurnRequest, now_ms};

/// Stop ends it at once, with no completion (a stopped process reports nothing more). With `steps` it thinks
/// first; with `still` its text stops growing for five seconds, and nothing says that it has ended.
pub(super) async fn play(
    req: &TurnRequest,
    tx: &mpsc::Sender<ProviderEvent>,
    stop: &StopGuard<'_>,
    secs: u64,
    lower: &str,
) {
    let now = now_ms();
    let item = |id: &str, updated_at_ms: i64, kind: TurnItemKind| {
        ProviderEvent::ItemUpserted(TurnItem {
            id: id.into(),
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
            ordinal: 0,
            created_at_ms: now,
            updated_at_ms,
            kind,
        })
    };
    let new_id = || format!("itm_{}", uuid::Uuid::now_v7().simple());
    let _ = tx
        .send(ProviderEvent::SessionBound {
            thread_id: req.thread_id.clone(),
            session_id: format!("replay_sess_{}", req.thread_id),
        })
        .await;
    if lower.contains(" steps") {
        let thought = TurnItemKind::Reasoning {
            text: "I look at the steps first.".into(),
            duration_ms: Some(1_000),
            collapsed: false,
        };
        let _ = tx.send(item(&new_id(), now, thought)).await;
    }
    let still = lower.contains(" still");
    let msg_id = new_id();
    let mut text = String::new();
    for step in 1..=secs * 2 {
        if !stop.pause(500).await {
            return;
        }
        if still && (7..17).contains(&step) {
            continue;
        }
        text.push_str(&format!("Step {step} done.\n"));
        let answer = TurnItemKind::AssistantMessage {
            text: text.clone(),
            streaming: step < secs * 2,
        };
        let _ = tx.send(item(&msg_id, now_ms(), answer)).await;
    }
    let _ = tx
        .send(ProviderEvent::TurnCompleted {
            thread_id: req.thread_id.clone(),
            run_id: req.run_id.clone(),
        })
        .await;
}
