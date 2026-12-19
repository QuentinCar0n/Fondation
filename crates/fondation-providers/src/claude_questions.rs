//! Claude Code's `AskUserQuestion` tool as a question form.
//!
//! The CLI asks for it like any other tool call: a `can_use_tool` `control_request` whose `input`
//! is `{ "questions": [{ "question", "header", "options": [{ "label", "description", "preview"? }],
//! "multiSelect" }] }` (1–4 questions, 2–4 options each, plus a free "Other" answer). The adapter
//! shows it as a `UserInputRequest` with `questions` (ids `q1`, `q2`, … in order) and answers
//! with the Agent SDK's format: `allow` with `updatedInput` = the original input plus `answers`,
//! keyed by question text, each answer the chosen label, the checked labels joined by ", ", or
//! the free text the user typed. Dismissing the form denies the call with a message Claude reads.

use std::collections::BTreeMap;

use fondation_protocol::{
    TurnItemKind, USER_INPUT_CLOSED, UserInputAnswer, UserInputOption, UserInputQuestion,
};
use serde_json::{Value, json};

/// Tool name of Claude Code's question form.
pub const TOOL_NAME: &str = "AskUserQuestion";

/// Deny message when the user dismisses the form without answering.
pub const DISMISSED_MESSAGE: &str = "The user dismissed these questions without answering. Do \
not ask them again with AskUserQuestion: continue with your best judgment, or ask in plain text \
and end your turn if you cannot go on without an answer.";

/// Deny message when the form closes without the user (Stop, the turn ended).
pub const CLOSED_MESSAGE: &str = "The questions were closed before the user answered.";

/// Id of question `index` (0-based) of the form.
pub fn question_id(index: usize) -> String {
    format!("q{}", index + 1)
}

/// The questions of an `AskUserQuestion` input, or `None` when it has none Fondation can show.
pub fn parse(input: &Value) -> Option<Vec<UserInputQuestion>> {
    let raw = input.get("questions")?.as_array()?;
    let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).map(str::to_string);
    let questions: Vec<UserInputQuestion> = raw
        .iter()
        .enumerate()
        .filter_map(|(i, q)| {
            let text = s(q, "question").filter(|t| !t.trim().is_empty())?;
            let options = q
                .get("options")
                .and_then(Value::as_array)
                .map(|opts| {
                    opts.iter()
                        .filter_map(|o| {
                            // An option may also come as a bare string.
                            let label = o
                                .as_str()
                                .map(str::to_string)
                                .or_else(|| s(o, "label"))
                                .filter(|l| !l.trim().is_empty())?;
                            Some(UserInputOption {
                                label,
                                description: s(o, "description").filter(|d| !d.is_empty()),
                                value: None,
                                preview: s(o, "preview").filter(|p| !p.trim().is_empty()),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            Some(UserInputQuestion {
                id: question_id(i),
                header: s(q, "header").unwrap_or_default(),
                question: text,
                options,
                multi_select: q.get("multiSelect").and_then(Value::as_bool) == Some(true),
                min_selections: None,
                // Claude's form always offers "Other": a free answer under the options.
                allow_custom_answer: Some(true),
                initial_answer: None,
                required: Some(true),
            })
        })
        .collect();
    // Ids follow the original order: a question dropped as malformed would shift the answers.
    (!questions.is_empty() && questions.len() == raw.len()).then_some(questions)
}

/// One-line summary of the form, for the collapsed card and the timeline row.
pub fn prompt(questions: &[UserInputQuestion]) -> String {
    match questions {
        [one] => one.question.clone(),
        many => {
            let headers: Vec<&str> = many
                .iter()
                .map(|q| q.header.trim())
                .filter(|h| !h.is_empty())
                .collect();
            if headers.len() == many.len() {
                format!("{} questions: {}", many.len(), headers.join(" · "))
            } else {
                format!("{} questions", many.len())
            }
        }
    }
}

/// The card of an `AskUserQuestion` call.
pub fn card_kind(card_request_id: &str, questions: Vec<UserInputQuestion>) -> TurnItemKind {
    TurnItemKind::UserInputRequest {
        request_id: card_request_id.to_string(),
        prompt: prompt(&questions),
        options: vec![],
        answer: None,
        answer_attachments: vec![],
        multi_select: false,
        questions,
        answers: Default::default(),
        dismissible: true,
    }
}

/// The card closed without an answer (turn ended, CLI withdrew the call).
pub fn closed(kind: &mut TurnItemKind) -> bool {
    match kind {
        TurnItemKind::UserInputRequest { answer, .. } if answer.is_none() => {
            *answer = Some(USER_INPUT_CLOSED.to_string());
            true
        }
        _ => false,
    }
}

/// `answers` of the `updatedInput`: question text → answer text, in the form's order.
pub fn answers_by_question(
    input: &Value,
    answers: &BTreeMap<String, UserInputAnswer>,
) -> serde_json::Map<String, Value> {
    let mut out = serde_json::Map::new();
    let Some(raw) = input.get("questions").and_then(Value::as_array) else {
        return out;
    };
    for (i, q) in raw.iter().enumerate() {
        let Some(text) = q.get("question").and_then(Value::as_str) else {
            continue;
        };
        let Some(a) = answers.get(&question_id(i)) else {
            continue;
        };
        let shown = match a {
            UserInputAnswer::Text(t) => t.trim().to_string(),
            UserInputAnswer::Choices(c) => c.join(", "),
        };
        out.insert(text.to_string(), Value::String(shown));
    }
    out
}

/// The `control_response` body that hands Claude the user's answers.
pub fn answer_response(
    input: &Value,
    tool_use_id: Option<&str>,
    answers: &BTreeMap<String, UserInputAnswer>,
) -> Value {
    let mut updated = match input {
        Value::Object(m) => m.clone(),
        _ => serde_json::Map::new(),
    };
    updated.insert(
        "answers".into(),
        Value::Object(answers_by_question(input, answers)),
    );
    let mut r = json!({ "behavior": "allow", "updatedInput": Value::Object(updated) });
    if let Some(id) = tool_use_id {
        r["toolUseID"] = json!(id);
    }
    r
}

/// The `control_response` body that closes the form without answers: `message` is what Claude
/// reads as the tool's result.
pub fn deny_response(tool_use_id: Option<&str>, message: &str) -> Value {
    let mut r = json!({ "behavior": "deny", "message": message });
    if let Some(id) = tool_use_id {
        r["toolUseID"] = json!(id);
    }
    r
}

/// Deny message for a form answered by a plain text (a message sent while it was open, or an
/// adapter path without answers by question).
pub fn text_message(text: &str) -> String {
    format!(
        "The user did not pick from the form and wrote instead:\n{}",
        text.trim()
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input() -> Value {
        json!({ "questions": [
            { "question": "Which auth method?", "header": "Auth", "multiSelect": false,
              "options": [
                { "label": "OAuth (Recommended)", "description": "Sign in with GitHub" },
                { "label": "API key", "description": "Paste a key", "preview": "```\nKEY=…\n```" } ] },
            { "question": "Which platforms?", "header": "Platforms", "multiSelect": true,
              "options": [ { "label": "iOS", "description": "iPhone" },
                           { "label": "macOS", "description": "Mac" } ] }
        ], "metadata": { "source": "x" } })
    }

    #[test]
    fn parses_every_question_with_previews() {
        let qs = parse(&input()).unwrap();
        assert_eq!(qs.len(), 2);
        assert_eq!(qs[0].id, "q1");
        assert_eq!(qs[0].header, "Auth");
        assert!(!qs[0].multi_select);
        assert_eq!(qs[0].options[1].preview.as_deref(), Some("```\nKEY=…\n```"));
        assert_eq!(
            qs[0].options[0].description.as_deref(),
            Some("Sign in with GitHub")
        );
        assert!(qs[1].multi_select);
        assert_eq!(qs[1].allow_custom_answer, Some(true));
        assert_eq!(prompt(&qs), "2 questions: Auth · Platforms");
    }

    #[test]
    fn malformed_forms_are_refused() {
        assert!(parse(&json!({})).is_none());
        assert!(parse(&json!({ "questions": [] })).is_none());
        // A question without text would shift the ids of the others.
        assert!(
            parse(&json!({ "questions": [{ "header": "x" }, { "question": "ok" }] })).is_none()
        );
    }

    #[test]
    fn answers_follow_the_sdk_format() {
        let mut a = BTreeMap::new();
        a.insert("q1".into(), UserInputAnswer::Text("API key".into()));
        a.insert(
            "q2".into(),
            UserInputAnswer::Choices(vec!["iOS".into(), "macOS".into()]),
        );
        let r = answer_response(&input(), Some("toolu_9"), &a);
        assert_eq!(r["behavior"], "allow");
        assert_eq!(r["toolUseID"], "toolu_9");
        assert_eq!(
            r["updatedInput"]["answers"]["Which auth method?"],
            "API key"
        );
        assert_eq!(
            r["updatedInput"]["answers"]["Which platforms?"],
            "iOS, macOS"
        );
        // The original input is kept around the answers.
        assert_eq!(r["updatedInput"]["questions"], input()["questions"]);
        assert_eq!(r["updatedInput"]["metadata"]["source"], "x");
    }

    #[test]
    fn closing_marks_only_open_cards() {
        let mut k = card_kind("ask_1", parse(&input()).unwrap());
        assert!(closed(&mut k));
        assert!(!closed(&mut k));
    }
}
