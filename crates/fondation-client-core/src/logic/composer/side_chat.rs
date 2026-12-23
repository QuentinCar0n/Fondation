//! The side chat of a thread (`SurfaceViews.swift`): a thread of its own, linked to the one on
//! screen.

use super::TurnAttachment;
use super::send::NewThread;
use crate::logic::swift;

/// The thread to create for the first message of a side chat; `None` when there is nothing to
/// send. `default_provider`: the machine's `default_provider_instance_id`.
#[uniffi::export]
pub fn new_side_chat(
    text: String,
    attachments: Vec<TurnAttachment>,
    project_id: String,
    parent_thread_id: Option<String>,
    default_provider: Option<String>,
) -> Option<NewThread> {
    let text = swift::trim(&text);
    if text.is_empty() && attachments.is_empty() {
        return None;
    }
    let title = match (text, attachments.first()) {
        ("", Some(file)) => &file.filename,
        ("", None) => "Side chat",
        (t, _) => t,
    };
    Some(NewThread {
        project_id,
        title: swift::prefix(title, 48).into(),
        provider: default_provider,
        model: None,
        runtime_mode: None,
        interaction_mode: None,
        use_worktree: false,
        base_branch: None,
        is_side_chat: true,
        parent_thread_id,
        thread_id: None,
        idempotency_key: None,
    })
}

/// What the choice of a side chat reads of a thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SideChatThread {
    pub id: String,
    pub is_side_chat: bool,
    pub parent_thread_id: Option<String>,
    pub last_seq: u64,
}

/// The side chat to show again when a thread opens: its latest one. Look in the active threads
/// first; without one there, in `GET /api/threads/{id}/family`.
#[uniffi::export]
pub fn latest_side_chat(parent_thread_id: String, threads: Vec<SideChatThread>) -> Option<String> {
    threads
        .into_iter()
        .filter(|t| {
            t.is_side_chat && t.parent_thread_id.as_deref() == Some(parent_thread_id.as_str())
        })
        // The first of equals, as `max(by:)`.
        .reduce(|best, t| if t.last_seq > best.last_seq { t } else { best })
        .map(|t| t.id)
}

/// What an item of a side chat can do. Its actions go to the side chat's thread, never to the
/// one on screen; the other actions of the timeline do nothing there.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SideChatAction {
    Approve,
    AnswerQuestion,
    SubmitSecret,
    ApprovePlan,
    FetchCommandOutput,
    AnswerRequest,
}

#[uniffi::export]
pub fn side_chat_actions() -> Vec<SideChatAction> {
    use SideChatAction::*;
    vec![
        Approve,
        AnswerQuestion,
        SubmitSecret,
        ApprovePlan,
        FetchCommandOutput,
        AnswerRequest,
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(name: &str) -> TurnAttachment {
        TurnAttachment {
            hash_blake3: "h".into(),
            filename: name.into(),
            mime: "m".into(),
            size_bytes: 1,
        }
    }
    fn title(text: &str, files: Vec<TurnAttachment>) -> Option<String> {
        new_side_chat(text.into(), files, "p".into(), Some("t".into()), None).map(|n| n.title)
    }

    /// Written from `send()` of the side chat panel.
    #[test]
    fn the_first_message_names_the_side_chat() {
        assert_eq!(title(" Why? ", vec![]).as_deref(), Some("Why?"));
        assert_eq!(title(&"é".repeat(60), vec![]).unwrap().chars().count(), 48);
        assert_eq!(title(" ", vec![file("a.png")]).as_deref(), Some("a.png"));
        assert_eq!(title(" ", vec![]), None);
        let n = new_side_chat("x".into(), vec![], "p".into(), Some("t".into()), None).unwrap();
        assert!(n.is_side_chat);
        assert_eq!(n.parent_thread_id.as_deref(), Some("t"));
    }

    /// Written from `restoreSideChat`.
    #[test]
    fn the_latest_side_chat_of_the_parent_comes_back() {
        let t = |id: &str, side, parent: &str, last_seq| SideChatThread {
            id: id.into(),
            is_side_chat: side,
            parent_thread_id: Some(parent.into()),
            last_seq,
        };
        let all = vec![
            t("a", true, "p", 3),
            t("b", true, "p", 9),
            t("c", true, "q", 20),
            t("d", false, "p", 30),
        ];
        assert_eq!(
            latest_side_chat("p".into(), all.clone()).as_deref(),
            Some("b")
        );
        assert_eq!(latest_side_chat("z".into(), all), None);
    }
}
