//! Replay triggers for the feedback and handoff request cards (FeedbackRequestCard,
//! HandoffRequestCard) and the broken HTML render ("Page unavailable").
use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{ProviderAdapter, ProviderEvent, ReplayAdapter, TurnRequest};

async fn kinds(text: &str) -> Vec<TurnItemKind> {
    let adapter = ReplayAdapter::new("replay");
    let (tx, mut rx) = fondation_providers::event_channel();
    adapter
        .run_turn(
            TurnRequest {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                cwd: std::env::temp_dir(),
                text: text.into(),
                model_id: None,
                provider_session_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                mcp_endpoint_url: None,
                session_mcp: Default::default(),
                handoff_context: None,
                memory_context: None,
                model_options: None,
                env: vec![],
                lost_session_replay: None,
            },
            tx,
        )
        .await
        .unwrap();
    let mut out = vec![];
    while let Ok(ev) = rx.try_recv() {
        if let ProviderEvent::ItemUpserted(item) = ev {
            out.push(item.kind);
        }
    }
    out
}

#[tokio::test]
async fn feedback_request_carries_report_and_outline() {
    let ks = kinds("/feedbackrequest").await;
    let (preview, trace) = ks
        .iter()
        .find_map(|k| match k {
            TurnItemKind::FeedbackRequest {
                preview,
                trace,
                response: None,
                ..
            } => Some((preview.clone(), trace.clone())),
            _ => None,
        })
        .expect("feedback request");
    assert_eq!(preview.unwrap().kind, "bug");
    let trace = trace.unwrap();
    assert_eq!(trace.turns, 2);
    assert_eq!(trace.entries.len(), 3);
}

#[tokio::test]
async fn handoff_request_lists_machines_or_none() {
    let count = |ks: &[TurnItemKind]| {
        ks.iter().find_map(|k| match k {
            TurnItemKind::HandoffRequest {
                candidates, status, ..
            } if status == "pending" => Some(candidates.len()),
            _ => None,
        })
    };
    assert_eq!(count(&kinds("/handoff").await), Some(2));
    assert_eq!(count(&kinds("/handoff none").await), Some(0));
}

#[tokio::test]
async fn broken_html_render_has_no_document() {
    let html = |ks: Vec<TurnItemKind>| {
        ks.into_iter().find_map(|k| match k {
            TurnItemKind::HtmlVisual { html, .. } => Some(html),
            _ => None,
        })
    };
    assert_eq!(html(kinds("/html broken").await).as_deref(), Some(""));
    assert!(!html(kinds("/html").await).unwrap().is_empty());
}

#[tokio::test]
async fn mcp_app_call_carries_its_document() {
    let ks = kinds("/mcpapp").await;
    let html = ks
        .iter()
        .find_map(|k| match k {
            TurnItemKind::DynamicTool {
                server: Some(s),
                app_html: Some(h),
                ..
            } if s == "charts" => Some(h.clone()),
            _ => None,
        })
        .expect("mcp app call");
    assert!(html.contains("ui/request-display-mode"));
    assert!(html.contains("ui/notifications/request-teardown"));
}
