//! Rules of the composer on a computer (`ComposerTimelineExtras.swift`, `MacFollowUpRouting.swift`):
//! what the send button does and says, the compaction before a send, what is sent with a reply or
//! a citation, and the prompts put aside.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::TurnAttachment;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

/// The state the send button speaks of.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SendButtonFacts {
    pub connected: bool,
    /// A message waits for the connection.
    pub held: bool,
    /// The thread stopped at a usage limit.
    pub paused: bool,
    pub editing_queued: bool,
    /// Tokens to summarize before the send, when "Compact" is on.
    pub compact_tokens: Option<u64>,
    pub working: bool,
    /// `queue`, `steer`, or another value: the machine decides.
    pub follow_up: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SendButtonTexts {
    pub label: String,
    pub help: String,
}

#[uniffi::export]
pub fn send_button_texts(facts: SendButtonFacts) -> SendButtonTexts {
    let label = if !facts.connected {
        if facts.held {
            "Sending when ready"
        } else {
            "Environment disconnected"
        }
    } else if facts.editing_queued {
        "Update queued message"
    } else if facts.paused {
        "Resume thread"
    } else if facts.compact_tokens.is_some() {
        "Compact and send"
    } else if facts.working {
        match facts.follow_up.as_str() {
            "queue" => "Queue message",
            "steer" => "Steer message",
            _ => "Send follow-up",
        }
    } else {
        "Submit message"
    };
    SendButtonTexts {
        label: label.into(),
        help: match facts.compact_tokens {
            Some(t) => format!(
                "Summarize {} tokens of history, then send",
                history_tokens_text(t)
            ),
            None => "Send message".into(),
        },
    }
}

/// 950, 9.5k, 45k, 1.2m.
#[uniffi::export]
pub fn history_tokens_text(tokens: u64) -> String {
    let n = tokens as f64;
    let tenth = |x: f64| x.round() / 10.0;
    match tokens {
        0..1000 => tokens.to_string(),
        1000..10_000 => format!("{}k", tenth(n / 100.0)),
        10_000..999_500 => format!("{:.0}k", (n / 1000.0).round()),
        _ => format!("{}m", tenth(n / 100_000.0)),
    }
}

/// One item of the thread, for the estimate.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HistoryItem {
    pub item_type: String,
    /// Characters of its text.
    pub characters: u64,
}

/// Tokens worth a compaction before the next message: an hour of rest (the cache of the provider
/// is gone) and 20 000 tokens since the last compaction. The app asks it for a thread at rest.
#[uniffi::export]
pub fn compaction_tokens(
    items: Vec<HistoryItem>,
    last_activity_ms: i64,
    now_ms: i64,
) -> Option<u64> {
    if items.is_empty() || now_ms - last_activity_ms <= 3_600_000 {
        return None;
    }
    let from = items
        .iter()
        .rposition(|i| i.item_type == "compaction")
        .map_or(0, |i| i + 1);
    let tokens = items[from..].iter().map(|i| i.characters).sum::<u64>() / 4;
    (tokens >= 20_000).then_some(tokens)
}

/// `steer` or `queue`; the other one with the alternate key.
#[uniffi::export]
pub fn follow_up_behavior(preference: String, alternate: bool) -> String {
    let queue = (preference == "queue") != alternate;
    if queue { "queue" } else { "steer" }.into()
}

/// The `mode` of `POST /api/threads/{id}/followup`: the choice of this device when the shared
/// setting asks for it, else the machine decides, or does the opposite with the alternate key.
#[uniffi::export]
pub fn follow_up_request_mode(setting: String, preference: String, alternate: bool) -> String {
    if setting == "ask" {
        return follow_up_behavior(preference, alternate);
    }
    if alternate { "opposite" } else { "auto" }.into()
}

/// The provider and the title of a new thread: the first 48 characters of its message.
#[uniffi::export]
pub fn draft_thread_title(message: String, model: Option<String>) -> String {
    let title = swift::prefix(swift::trim(&message), 48).to_string();
    match (title.is_empty(), model) {
        (true, None) => "New chat".into(),
        (true, Some(m)) => m,
        (false, None) => title,
        (false, Some(m)) => format!("{title} ({m})"),
    }
}

/// A passage of a reply put in the message, with what the user says of it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerCitation {
    pub text: String,
    pub comment: String,
}

pub const COMMENT_LIMIT: u32 = 2000;

#[uniffi::export]
pub fn citation_comment_limit() -> u32 {
    COMMENT_LIMIT
}

/// The passage on one line, 60 characters at most.
#[uniffi::export]
pub fn composer_citation_label(text: String) -> String {
    let line = text
        .split(['\n', '\r'])
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    if swift::count(&line) <= 60 {
        return line;
    }
    swift::prefix(&line, 60).to_string() + "\u{2026}"
}

/// `> ` before every line.
#[uniffi::export]
pub fn quoted_markdown(text: String) -> String {
    text.split('\n')
        .map(|l| format!("> {l}"))
        .collect::<Vec<_>>()
        .join("\n")
}

/// The question a side chat starts from: the passage, then room for the words of the user.
#[uniffi::export]
pub fn side_chat_question(selection: String) -> String {
    format!("/side {}\n\n", quoted_markdown(selection))
}

const TRIAGE: &str = "Triage a Fondation problem. Read Fondation's logs (`fondationd doctor`, `fondationd diagnostics`) and source on this machine to find the cause. Ask before you apply a fix or post anything.\n\n";

/// What is sent: the passages with their comments, the reply quoted, then the message.
#[uniffi::export]
pub fn message_to_send(
    prompt: String,
    citations: Vec<ComposerCitation>,
    reply_to: Option<String>,
    triage: bool,
) -> String {
    if triage {
        return format!("{TRIAGE}{prompt}");
    }
    let mut parts: Vec<String> = Vec::new();
    if let Some(q) = reply_to {
        parts.push(quoted_markdown(q));
    }
    let cited = !citations.is_empty();
    for c in citations {
        let quote = quoted_markdown(c.text);
        let comment = swift::trim(&c.comment);
        parts.push(if comment.is_empty() {
            quote
        } else {
            format!("{quote}\n\n{comment}")
        });
    }
    if !cited || !swift::trim(&prompt).is_empty() {
        parts.push(prompt);
    }
    parts.join("\n\n")
}

/// "Add to chat": the text after what is there, on a line of its own.
#[uniffi::export]
pub fn prompt_with_line(prompt: String, text: String) -> String {
    if prompt.is_empty() || prompt.ends_with('\n') {
        prompt + &text
    } else {
        format!("{prompt}\n{text}")
    }
}

/// What is dropped or chosen in the Attach panel: after a space.
#[uniffi::export]
pub fn prompt_with_word(prompt: String, text: String) -> String {
    if prompt.is_empty() || prompt.ends_with([' ', '\n']) {
        prompt + &text
    } else {
        format!("{prompt} {text}")
    }
}

/// The prompt without a comment that was deleted where it was written.
#[uniffi::export]
pub fn prompt_without(prompt: String, text: String) -> String {
    if text.is_empty() || !prompt.contains(&text) {
        return prompt;
    }
    let mut out = prompt.replacen(&text, "", 1);
    while out.contains("\n\n\n") {
        out = out.replace("\n\n\n", "\n\n");
    }
    out
}

/// A paste this long becomes a file.
#[uniffi::export]
pub fn is_large_paste(text: String) -> bool {
    // As many bytes as characters or more: the bytes decide.
    text.len() >= 32_768
}

/// `pasted-text.txt`, then `pasted-text-2.txt`: a name that is not taken.
#[uniffi::export]
pub fn pasted_text_name(taken: Vec<String>) -> String {
    let taken: Vec<String> = taken.iter().map(|t| t.to_lowercase()).collect();
    let mut name = "pasted-text.txt".to_string();
    let mut n = 2;
    while taken.contains(&name) {
        name = format!("pasted-text-{n}.txt");
        n += 1;
    }
    name
}

/// A prompt put aside.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct StashedPrompt {
    pub id: String,
    pub text: String,
    pub attachments: Vec<TurnAttachment>,
    pub created_at_ms: i64,
}

const STASH: &str = "composerStash";
const STASH_KEY: &str = "prompts";
const STASH_MOST: usize = 50;

/// The rows as they are on the disk. One of another version is kept, though not shown.
fn stash_rows(state: &DeviceState) -> Vec<Value> {
    match state.get(STASH, STASH_KEY) {
        Some(Value::Array(rows)) => rows,
        _ => Vec::new(),
    }
}

fn is_prompt(row: &Value, id: &str) -> bool {
    row["id"].as_str() == Some(id)
}

fn read_prompt(row: &Value) -> Option<StashedPrompt> {
    serde_json::from_value(row.clone()).ok()
}

fn has_content(text: &str, attachments: &[TurnAttachment]) -> bool {
    !swift::trim(text).is_empty() || !attachments.is_empty()
}

fn save_stash(state: &DeviceState, rows: Vec<Value>) -> Result<(), StateError> {
    state.put(STASH, STASH_KEY, Value::Array(rows))
}

/// Puts a prompt at the top and keeps the newest ones. False: there was nothing to put.
fn push_prompt(rows: &mut Vec<Value>, text: String, files: Vec<TurnAttachment>, now: i64) -> bool {
    if !has_content(&text, &files) {
        return false;
    }
    let prompt = StashedPrompt {
        id: uuid::Uuid::new_v4().to_string(),
        text,
        attachments: files,
        created_at_ms: now,
    };
    rows.insert(0, serde_json::json!(prompt));
    rows.truncate(STASH_MOST);
    true
}

/// The prompts put aside, the newest first.
#[uniffi::export]
pub fn stashed_prompts(state: &DeviceState) -> Vec<StashedPrompt> {
    stash_rows(state).iter().filter_map(read_prompt).collect()
}

/// False when there is nothing to put aside.
#[uniffi::export]
pub fn stash_prompt(
    state: &DeviceState,
    text: String,
    attachments: Vec<TurnAttachment>,
    now_ms: i64,
) -> Result<bool, StateError> {
    let mut rows = stash_rows(state);
    if !push_prompt(&mut rows, text, attachments, now_ms) {
        return Ok(false);
    }
    save_stash(state, rows)?;
    Ok(true)
}

/// Takes a prompt back. What the composer holds goes aside in its place, at the top.
#[uniffi::export]
pub fn restore_stashed_prompt(
    state: &DeviceState,
    id: String,
    text: String,
    attachments: Vec<TurnAttachment>,
    now_ms: i64,
) -> Result<Option<StashedPrompt>, StateError> {
    let mut rows = stash_rows(state);
    let Some(at) = rows.iter().position(|p| is_prompt(p, &id)) else {
        return Ok(None);
    };
    let Some(back) = read_prompt(&rows.remove(at)) else {
        return Ok(None);
    };
    push_prompt(&mut rows, text, attachments, now_ms);
    // One write for both: a disk that refuses it changes nothing.
    save_stash(state, rows)?;
    Ok(Some(back))
}

#[uniffi::export]
pub fn delete_stashed_prompt(state: &DeviceState, id: String) -> Result<(), StateError> {
    let mut rows = stash_rows(state);
    rows.retain(|p| !is_prompt(p, &id));
    save_stash(state, rows)
}

/// "just now", "5m ago", "3h ago", "2d ago".
#[uniffi::export]
pub fn stash_age(created_at_ms: i64, now_ms: i64) -> String {
    match (now_ms - created_at_ms).max(0) / 1000 {
        0..60 => "just now".into(),
        s @ 60..3600 => format!("{}m ago", s / 60),
        s @ 3600..86_400 => format!("{}h ago", s / 3600),
        s => format!("{}d ago", s / 86_400),
    }
}

/// The label of the thread's branch menu "Send now" on a queued message.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SendNowTexts {
    /// "Send into the current turn".
    pub title: String,
    /// The message goes to the front of the queue instead: a command of the provider cannot join
    /// a running turn.
    pub moves_to_front: bool,
}

#[uniffi::export]
pub fn send_now_texts(text: String, working: bool) -> SendNowTexts {
    let command = text.starts_with('/') && !text.starts_with("/goal");
    let front = working && command;
    SendNowTexts {
        title: if front {
            "Move this command to the front of the queue"
        } else if working {
            "Send into the current turn"
        } else {
            "Start a turn with this message"
        }
        .into(),
        moves_to_front: front,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn facts() -> SendButtonFacts {
        SendButtonFacts {
            connected: true,
            held: false,
            paused: false,
            editing_queued: false,
            compact_tokens: None,
            working: false,
            follow_up: "auto".into(),
        }
    }

    #[test]
    fn the_send_button_says_what_it_does() {
        let label = |change: &dyn Fn(&mut SendButtonFacts)| {
            let mut f = facts();
            change(&mut f);
            send_button_texts(f).label
        };
        assert_eq!(label(&|_| {}), "Submit message");
        assert_eq!(label(&|f| f.connected = false), "Environment disconnected");
        assert_eq!(label(&|f| f.paused = true), "Resume thread");
        assert_eq!(label(&|f| f.working = true), "Send follow-up");
        assert_eq!(
            label(&|f| {
                f.paused = true;
                f.editing_queued = true;
            }),
            "Update queued message"
        );
        let compact = send_button_texts(SendButtonFacts {
            compact_tokens: Some(45_400),
            ..facts()
        });
        assert_eq!(compact.label, "Compact and send");
        assert_eq!(compact.help, "Summarize 45k tokens of history, then send");
        for (n, text) in [
            (950, "950"),
            (1000, "1k"),
            (9_540, "9.5k"),
            (999_499, "999k"),
            (1_240_000, "1.2m"),
        ] {
            assert_eq!(history_tokens_text(n), text);
        }
    }

    #[test]
    fn a_long_rest_and_a_long_history_ask_for_a_compaction() {
        let item = |kind: &str, characters: u64| HistoryItem {
            item_type: kind.into(),
            characters,
        };
        let long = vec![item("user_message", 50_000), item("command", 40_000)];
        assert_eq!(compaction_tokens(long.clone(), 0, 3_600_001), Some(22_500));
        assert_eq!(compaction_tokens(long.clone(), 0, 3_600_000), None);
        let mut done = long;
        done.insert(1, item("compaction", 0));
        assert_eq!(compaction_tokens(done, 0, 9_000_000), None);
    }

    #[test]
    fn follow_ups_and_titles() {
        let mode = |s: &str, p: &str, a| follow_up_request_mode(s.into(), p.into(), a);
        assert_eq!(mode("ask", "steer", false), "steer");
        assert_eq!(mode("ask", "steer", true), "queue");
        assert_eq!(mode("ask", "queue", true), "steer");
        assert_eq!(mode("auto", "queue", false), "auto");
        assert_eq!(mode("queue", "queue", true), "opposite");
        assert_eq!(draft_thread_title("  ".into(), None), "New chat");
        assert_eq!(draft_thread_title("hi".into(), Some("X".into())), "hi (X)");
        assert_eq!(draft_thread_title("a".repeat(60), None).len(), 48);
    }

    #[test]
    fn what_is_sent() {
        let c = |text: &str, comment: &str| ComposerCitation {
            text: text.into(),
            comment: comment.into(),
        };
        let send =
            |p: &str, c, r: Option<&str>| message_to_send(p.into(), c, r.map(Into::into), false);
        assert_eq!(send("hi", vec![], None), "hi");
        assert_eq!(send("hi", vec![], Some("a\nb")), "> a\n> b\n\nhi");
        assert_eq!(
            send(" ", vec![c("x", " why "), c("y", "")], None),
            "> x\n\nwhy\n\n> y"
        );
        assert!(message_to_send("p".into(), vec![], None, true).starts_with("Triage a Fondation"));
        assert_eq!(composer_citation_label("a\n\nb".into()), "a b");
        assert_eq!(composer_citation_label("a".repeat(61)).chars().count(), 61);
        assert_eq!(prompt_with_line("a".into(), "b".into()), "a\nb");
        assert_eq!(prompt_with_word("a".into(), "b".into()), "a b");
        assert_eq!(prompt_without("a\n\nb\n\nc".into(), "b".into()), "a\n\nc");
        assert_eq!(
            pasted_text_name(vec!["Pasted-Text.txt".into(), "pasted-text-2.txt".into()]),
            "pasted-text-3.txt"
        );
        assert!(send_now_texts("/x".into(), true).moves_to_front);
        assert!(!send_now_texts("/goal x".into(), true).moves_to_front);
        assert_eq!(
            send_now_texts("/x".into(), false).title,
            "Start a turn with this message"
        );
    }

    #[test]
    fn a_restore_the_disk_refuses_loses_nothing() {
        let s = DeviceState::in_memory();
        stash_prompt(&s, "aside".into(), vec![], 0).unwrap();
        let id = stashed_prompts(&s)[0].id.clone();
        // The first write of a call passes, a second one would not.
        s.refuse_writes(STASH, 1);
        let back = restore_stashed_prompt(&s, id, "typed".into(), vec![], 1);
        let kept = stashed_prompts(&s);
        assert_eq!(back.unwrap().unwrap().text, "aside");
        assert_eq!((kept.len(), kept[0].text.as_str()), (1, "typed"));
    }

    #[test]
    fn a_prompt_of_a_newer_version_does_not_empty_the_stash() {
        let s = DeviceState::in_memory();
        stash_prompt(&s, "mine".into(), vec![], 0).unwrap();
        let mut rows = stash_rows(&s);
        rows.push(serde_json::json!({"id": "new", "text": {"rich": true}}));
        s.put(STASH, STASH_KEY, Value::Array(rows)).unwrap();
        stash_prompt(&s, "again".into(), vec![], 1).unwrap();
        let texts: Vec<_> = stashed_prompts(&s).into_iter().map(|p| p.text).collect();
        assert_eq!(texts, ["again", "mine"]);
        assert_eq!(
            stash_rows(&s).len(),
            3,
            "the other row is still on the disk"
        );
    }

    #[test]
    fn titles_and_labels_never_cut_a_character() {
        let flags = "🇫🇷".repeat(70);
        assert_eq!(draft_thread_title(flags.clone(), None), "🇫🇷".repeat(48));
        assert_eq!(composer_citation_label(flags), "🇫🇷".repeat(60) + "\u{2026}");
    }

    #[test]
    fn the_stash() {
        let s = DeviceState::in_memory();
        assert!(!stash_prompt(&s, " \n".into(), vec![], 0).unwrap());
        for i in 0..52 {
            stash_prompt(&s, format!("p{i}"), vec![], i).unwrap();
        }
        let list = stashed_prompts(&s);
        assert_eq!((list.len(), list[0].text.as_str()), (50, "p51"));
        let back = restore_stashed_prompt(&s, list[3].id.clone(), "now".into(), vec![], 99)
            .unwrap()
            .unwrap();
        assert_eq!(back.text, "p48");
        let list = stashed_prompts(&s);
        assert_eq!((list.len(), list[0].text.as_str()), (50, "now"));
        delete_stashed_prompt(&s, list[0].id.clone()).unwrap();
        assert_eq!(stashed_prompts(&s)[0].text, "p51");
        assert_eq!(stash_age(0, 59_000), "just now");
        assert_eq!(stash_age(0, 7_200_000), "2h ago");
    }
}
