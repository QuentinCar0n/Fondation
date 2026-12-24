//! What a page of a thread (`GET /api/threads/{id}`) gives outside the thread: a transcript to
//! copy, a title from the first message, the last messages of the card under the pointer.

use crate::logic::swift;
use unicode_properties::{GeneralCategoryGroup, UnicodeGeneralCategory};

use serde_json::Value;

struct Message {
    from_user: bool,
    text: String,
}

fn messages(page: &str) -> Vec<Message> {
    let page: Value = serde_json::from_str(page).unwrap_or_default();
    let items = page["items"].as_array().cloned().unwrap_or_default();
    items
        .iter()
        .filter_map(|i| {
            let kind = &i["kind"];
            let from_user = match kind["type"].as_str()? {
                "user_message" => true,
                "assistant_message" | "agent_message" => false,
                _ => return None,
            };
            let text = kind["text"].as_str().or(kind["markdown"].as_str())?;
            Some(Message {
                from_user,
                text: text.into(),
            })
        })
        .collect()
}

/// "User: ..." and "Assistant: ..." with an empty line between them.
#[uniffi::export]
pub fn thread_transcript(page: String) -> String {
    let lines: Vec<String> = messages(&page)
        .into_iter()
        .map(|m| {
            let who = if m.from_user { "User" } else { "Assistant" };
            format!("{who}: {}", m.text)
        })
        .collect();
    lines.join("\n\n")
}

/// `CharacterSet.punctuationCharacters` and the blanks: symbols such as `$` and `+` stay.
fn is_edge(c: char) -> bool {
    c.is_whitespace() || c.general_category_group() == GeneralCategoryGroup::Punctuation
}

/// A short title from the first message of the user: its first line, 7 words, 60 characters.
#[uniffi::export]
pub fn suggested_thread_title(page: String) -> Option<String> {
    let first = messages(&page).into_iter().find(|m| m.from_user)?.text;
    let line = first.split(['\n', '\r']).find(|l| !l.is_empty())?;
    let words: Vec<&str> = line.split(' ').filter(|w| !w.is_empty()).take(7).collect();
    let short = words.join(" ");
    let short = swift::prefix(&short, 60);
    let mut chars = short.trim_matches(is_edge).chars();
    let head = chars.next()?;
    Some(head.to_uppercase().chain(chars).collect())
}

/// The last 2 messages on one line each; those of the user start with "You: ".
#[uniffi::export]
pub fn thread_preview_lines(page: String) -> Vec<String> {
    let all = messages(&page);
    all[all.len().saturating_sub(2)..]
        .iter()
        .map(|m| {
            let who = if m.from_user { "You: " } else { "" };
            format!("{who}{}", m.text.replace('\n', " "))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const PAGE: &str = r#"{"items":[{"kind":{"type":"user_message","text":"\n  \"fix the login page, please: it loses the address of the user\"\nand more"}},
        {"kind":{"type":"command","command":"ls"}},{"kind":{"type":"assistant_message","text":"One\ntwo"}},{"kind":{"type":"user_message","text":"Thanks"}}]}"#;

    #[test]
    fn a_title_loses_the_punctuation_of_every_script() {
        let title = |text: &str| {
            let page =
                serde_json::json!({"items": [{"kind": {"type": "user_message", "text": text}}]});
            suggested_thread_title(page.to_string()).unwrap()
        };
        assert_eq!(title("请修复这个问题。"), "请修复这个问题");
        assert_eq!(title("「直して」"), "直して");
        assert_eq!(title("$5 (now)!"), "$5 (now");
        assert_eq!(title(&"🇫🇷".repeat(70)), "🇫🇷".repeat(60));
    }

    #[test]
    fn transcript_title_and_preview() {
        let t = thread_transcript(PAGE.into());
        assert!(t.ends_with("Assistant: One\ntwo\n\nUser: Thanks"));
        assert_eq!(
            suggested_thread_title(PAGE.into()).unwrap(),
            "Fix the login page, please: it loses"
        );
        assert_eq!(
            thread_preview_lines(PAGE.into()),
            ["One two", "You: Thanks"]
        );
        assert_eq!(suggested_thread_title("{}".into()), None);
        assert!(thread_preview_lines("x".into()).is_empty());
    }
}
