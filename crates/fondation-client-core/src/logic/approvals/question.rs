//! Questions of an agent (`PendingUserInput.swift`, `QuestionFormCard.swift`,
//! `QuestionAnswerAttachments.swift`): when the form can be sent and what it sends. The machine
//! checks the answers again and refuses incomplete ones.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use serde::{Deserialize, Deserializer};
use serde_json::json;

use super::ItemKind;
use crate::logic::composer::TurnAttachment;
use crate::logic::swift;

fn or_default<'de, D: Deserializer<'de>, T: Default + Deserialize<'de>>(
    d: D,
) -> Result<T, D::Error> {
    Ok(Option::deserialize(d)?.unwrap_or_default())
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct UserInputOption {
    pub label: String,
    pub description: Option<String>,
    /// What is sent; the label when `None`.
    pub value: Option<String>,
    pub preview: Option<String>,
}

/// One question of a request.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct UserInputQuestion {
    pub id: String,
    #[serde(default, deserialize_with = "or_default")]
    pub header: String,
    pub question: String,
    #[serde(default, deserialize_with = "or_default")]
    pub options: Vec<UserInputOption>,
    #[serde(default, deserialize_with = "or_default")]
    pub multi_select: bool,
    pub min_selections: Option<i32>,
    pub allow_custom_answer: Option<bool>,
    pub initial_answer: Option<String>,
    pub required: Option<bool>,
}

/// An answer: a text, or the options checked.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum UserInputAnswer {
    Text { text: String },
    Choices { values: Vec<String> },
}

impl UserInputAnswer {
    fn of(v: &serde_json::Value) -> Option<Self> {
        if let Some(s) = v.as_str() {
            return Some(Self::Text { text: s.into() });
        }
        let values = v
            .as_array()?
            .iter()
            .map(|x| x.as_str().map(Into::into))
            .collect::<Option<_>>()?;
        Some(Self::Choices { values })
    }

    fn to_json(&self) -> serde_json::Value {
        match self {
            Self::Text { text } => json!(text),
            Self::Choices { values } => json!(values),
        }
    }

    /// As the history shows it.
    fn display(&self) -> String {
        match self {
            Self::Text { text } => text.clone(),
            Self::Choices { values } if values.is_empty() => "None selected".into(),
            Self::Choices { values } => values.join(", "),
        }
    }
}

/// What the user did on one question.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct UserInputDraft {
    pub selected: Vec<String>,
    pub custom: Option<String>,
}

fn non_blank(s: Option<&str>) -> Option<&str> {
    s.map(swift::trim).filter(|t| !t.is_empty())
}

impl UserInputQuestion {
    /// A free field shows under the options unless the machine says no.
    fn allows_custom(&self) -> bool {
        self.allow_custom_answer != Some(false)
    }

    /// The offered option a value names: exactly, or by its label for one without a value.
    fn resolve(&self, value: &str) -> Option<String> {
        if self
            .options
            .iter()
            .any(|o| o.value.as_deref() == Some(value))
        {
            return Some(value.into());
        }
        let label = swift::trim(value);
        let known = |o: &UserInputOption| o.value.is_none() && swift::trim(&o.label) == label;
        (!label.is_empty() && self.options.iter().any(known)).then(|| label.into())
    }

    /// Offered options only, each once, in the order of the taps.
    fn selections(&self, draft: Option<&UserInputDraft>) -> Vec<String> {
        let mut seen = HashSet::new();
        draft
            .into_iter()
            .flat_map(|d| &d.selected)
            .filter_map(|v| self.resolve(v))
            .filter(|v| seen.insert(v.clone()))
            .collect()
    }

    /// `None` while the question is not answered.
    fn answer(&self, draft: Option<&UserInputDraft>) -> Option<UserInputAnswer> {
        let text = |t: &str| UserInputAnswer::Text { text: t.into() };
        let must_select =
            self.multi_select && self.required == Some(true) && self.min_selections.is_some();
        let typed = draft.and_then(|d| d.custom.as_deref());
        let custom = if !self.allows_custom() {
            None
        } else if self.initial_answer.is_some() {
            typed
        } else {
            non_blank(typed)
        };
        if let Some(c) = custom.filter(|c| !c.is_empty() && !must_select) {
            return Some(text(c));
        }
        if self.required == Some(false) && self.options.is_empty() {
            return Some(text(""));
        }
        let selected = self.selections(draft);
        let fallback = custom.map(text);
        if !self.multi_select {
            return selected.first().map(|s| text(s)).or(fallback);
        }
        if selected.is_empty() {
            // Nothing checked answers "none", unless the agent asks for a choice.
            return match fallback {
                _ if must_select => None,
                Some(f) => Some(f),
                None if self.required == Some(true) => None,
                None => Some(UserInputAnswer::Choices { values: vec![] }),
            };
        }
        let enough = selected.len() as i64 >= i64::from(self.min_selections.unwrap_or(1));
        enough.then_some(UserInputAnswer::Choices { values: selected })
    }
}

/// The questions of a `user_input_request`, from the raw `kind` of its item. Empty for a single
/// question, which has a prompt and options of its own.
#[uniffi::export]
pub fn request_questions(kind_json: String) -> Vec<UserInputQuestion> {
    ItemKind::parse(&kind_json)
        .and_then(|k| serde_json::from_value(k.get("questions")?.clone()).ok())
        .unwrap_or_default()
}

/// A tap on an option. One nobody offers changes nothing. The free text is cleared.
#[uniffi::export]
pub fn toggle_question_option(
    question: UserInputQuestion,
    draft: Option<UserInputDraft>,
    value: String,
) -> UserInputDraft {
    let Some(v) = question.resolve(&value) else {
        return draft.unwrap_or_default();
    };
    let mut selected = if question.multi_select {
        question.selections(draft.as_ref())
    } else {
        Vec::new()
    };
    match selected.iter().position(|s| *s == v) {
        Some(i) => {
            selected.remove(i);
        }
        None => selected.push(v),
    }
    UserInputDraft {
        selected,
        custom: Some(String::new()),
    }
}

/// The free text changed: it replaces the options as soon as it is not empty.
#[uniffi::export]
pub fn set_question_text(
    question: UserInputQuestion,
    draft: Option<UserInputDraft>,
    text: String,
) -> UserInputDraft {
    if !question.allows_custom() {
        return draft.unwrap_or_default();
    }
    let keep = question.initial_answer.is_none() && swift::trim(&text).is_empty();
    UserInputDraft {
        selected: if keep {
            question.selections(draft.as_ref())
        } else {
            Vec::new()
        },
        custom: Some(text),
    }
}

/// An option as the form draws it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QuestionOptionView {
    /// For `toggle_question_option`.
    pub value: String,
    pub label: String,
    /// Only when it says more than the label.
    pub description: Option<String>,
    pub preview: Option<String>,
    pub selected: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QuestionView {
    pub id: String,
    pub answered: bool,
    pub allows_custom: bool,
    pub options: Vec<QuestionOptionView>,
}

/// The whole form after a change.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QuestionForm {
    pub questions: Vec<QuestionView>,
    /// `1 of 3 answered`, for several questions.
    pub progress: Option<String>,
    pub can_submit: bool,
    /// `Submit answers`, or `Submit` for one question.
    pub submit_label: String,
    pub submit_accessibility_label: String,
}

/// `drafts`: by question id.
#[uniffi::export]
pub fn question_form(
    questions: Vec<UserInputQuestion>,
    drafts: HashMap<String, UserInputDraft>,
) -> QuestionForm {
    let views: Vec<QuestionView> = questions
        .iter()
        .map(|q| {
            let draft = drafts.get(&q.id);
            let typed =
                q.allows_custom() && non_blank(draft.and_then(|d| d.custom.as_deref())).is_some();
            let selected = q.selections(draft);
            QuestionView {
                id: q.id.clone(),
                answered: q.answer(draft).is_some(),
                allows_custom: q.allows_custom(),
                options: q
                    .options
                    .iter()
                    .map(|o| {
                        let value = o
                            .value
                            .clone()
                            .unwrap_or_else(|| swift::trim(&o.label).into());
                        QuestionOptionView {
                            // The free text replaces the options.
                            selected: !typed
                                && q.resolve(&value).is_some_and(|v| selected.contains(&v)),
                            value,
                            label: o.label.clone(),
                            description: o
                                .description
                                .clone()
                                .filter(|d| !d.is_empty() && *d != o.label),
                            preview: o.preview.clone(),
                        }
                    })
                    .collect(),
            }
        })
        .collect();
    let several = questions.len() > 1;
    let done = views.iter().filter(|q| q.answered).count();
    QuestionForm {
        progress: several.then(|| format!("{done} of {} answered", questions.len())),
        can_submit: answers(&questions, &drafts).is_some(),
        submit_label: if several { "Submit answers" } else { "Submit" }.into(),
        submit_accessibility_label: if several {
            "Submit answers"
        } else {
            "Submit answer"
        }
        .into(),
        questions: views,
    }
}

/// The question that becomes active after one is answered (a single choice picked, or the free
/// text confirmed): the next one still waiting, from the start again after the last. `None`:
/// stay. A multiple choice never moves on.
#[uniffi::export]
pub fn next_question(
    questions: Vec<UserInputQuestion>,
    drafts: HashMap<String, UserInputDraft>,
    after: u32,
) -> Option<u32> {
    let answered = |q: &UserInputQuestion| q.answer(drafts.get(&q.id)).is_some();
    let i = after as usize;
    if !answered(questions.get(i)?) {
        return None;
    }
    let n = questions.len();
    (1..=n)
        .map(|k| (i + k) % n)
        .find(|j| !answered(&questions[*j]) && questions[*j].required != Some(false))
        .map(|j| j as u32)
}

fn answers(
    questions: &[UserInputQuestion],
    drafts: &HashMap<String, UserInputDraft>,
) -> Option<HashMap<String, UserInputAnswer>> {
    let mut out = HashMap::new();
    for q in questions {
        match q.answer(drafts.get(&q.id)) {
            Some(a) => {
                out.insert(q.id.clone(), a);
            }
            None if q.required == Some(false) => {}
            None => return None,
        }
    }
    Some(out)
}

/// The `respond_user_input` command of a form; `None` while a question waits.
#[uniffi::export]
pub fn answer_questions_command(
    thread_id: String,
    request_id: String,
    questions: Vec<UserInputQuestion>,
    drafts: HashMap<String, UserInputDraft>,
) -> Option<String> {
    let answers: serde_json::Map<_, _> = answers(&questions, &drafts)?
        .into_iter()
        .map(|(id, a)| (id, a.to_json()))
        .collect();
    let command = json!({
        "type": "respond_user_input",
        "thread_id": thread_id,
        "request_id": request_id,
        "answer": "",
        "answers": answers,
    });
    Some(command.to_string())
}

/// The command of a single question. An empty answer dismisses it.
#[uniffi::export]
pub fn answer_question_command(
    thread_id: String,
    request_id: String,
    answer: String,
    attachments: Vec<TurnAttachment>,
) -> String {
    json!({
        "type": "respond_user_input",
        "thread_id": thread_id,
        "request_id": request_id,
        "answer": answer,
        "attachments": attachments,
    })
    .to_string()
}

/// "Dismiss without answering" of a form.
#[uniffi::export]
pub fn dismiss_questions_command(thread_id: String, request_id: String) -> String {
    json!({ "type": "dismiss_user_input", "thread_id": thread_id, "request_id": request_id })
        .to_string()
}

/// Why the answers were not taken; `None` when they were: load the thread again.
#[uniffi::export]
pub fn question_answer_failure(status: u16, body: String) -> Option<String> {
    match status {
        200..300 => None,
        0 => Some("The connection to the host was lost.".into()),
        _ if body.is_empty() => Some("Could not submit answers.".into()),
        _ => Some(body),
    }
}

/// The answer of the phone's single question card: the free text wins, then the options checked
/// in the order they are offered. `None`: nothing to submit.
#[uniffi::export]
pub fn single_question_answer(
    options: Vec<String>,
    multi_select: bool,
    selected: Vec<String>,
    custom: String,
) -> Option<String> {
    if let Some(t) = non_blank(Some(&custom)) {
        return Some(t.into());
    }
    if !multi_select {
        return selected.into_iter().next();
    }
    let chosen: Vec<String> = options
        .into_iter()
        .filter(|o| selected.contains(o))
        .collect();
    (!chosen.is_empty()).then(|| chosen.join(", "))
}

/// One question of an answered form.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AnsweredQuestion {
    pub header: String,
    pub question: String,
    /// The saved answer; the long dash character for one without an answer in a form that was
    /// closed another way; `None` when nothing shows.
    pub answer: Option<String>,
}

/// The record of an answered form.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AnsweredForm {
    /// `Answered 2 questions`, `Question · Skipped`.
    pub header: String,
    /// `Skipped`, `Closed without an answer` or `Answered in the chat`; `None` when answered.
    pub outcome: Option<String>,
    pub questions: Vec<AnsweredQuestion>,
    /// The message that answered it in the chat, under the list.
    pub chat_answer: Option<String>,
}

const DISMISSED: &str = "The user dismissed the question without answering.";
const CLOSED: &str = "The question closed before it was answered.";
const IN_CHAT: &str = "Answered in the chat";

/// From the raw `kind` of an answered `user_input_request` with several questions.
#[uniffi::export]
pub fn answered_form(kind_json: String) -> Option<AnsweredForm> {
    let k = ItemKind::parse(&kind_json)?;
    let questions = request_questions(kind_json);
    let saved = k.get("answers").and_then(|a| a.as_object());
    let answer = k.str("answer");
    let outcome = match answer {
        None => None,
        Some(DISMISSED) => Some("Skipped"),
        Some(CLOSED) => Some("Closed without an answer"),
        Some(_) => saved.is_none_or(|a| a.is_empty()).then_some(IN_CHAT),
    };
    let n = questions.len();
    let header = match (outcome, n > 1) {
        (None, true) => format!("Answered {n} questions"),
        (None, false) => "Answered question".into(),
        (Some(o), true) => format!("{n} questions · {o}"),
        (Some(o), false) => format!("Question · {o}"),
    };
    Some(AnsweredForm {
        header,
        questions: questions
            .into_iter()
            .map(|q| AnsweredQuestion {
                answer: saved
                    .and_then(|a| UserInputAnswer::of(a.get(&q.id)?))
                    .map(|a| a.display())
                    .or_else(|| outcome.map(|_| "\u{2014}".into())),
                header: q.header,
                question: q.question,
            })
            .collect(),
        chat_answer: answer
            .filter(|a| outcome == Some(IN_CHAT) && !a.is_empty())
            .map(Into::into),
        outcome: outcome.map(Into::into),
    })
}

/// Most files of one answer.
const MAX_FILES: usize = 100;

#[derive(Default)]
struct Files {
    drafts: HashMap<String, Vec<TurnAttachment>>,
    uploads: HashMap<String, u32>,
}

/// Files joined to the free answer of a question, by request, until it is sent. One for the app.
#[derive(Default, uniffi::Object)]
pub struct QuestionAttachments {
    inner: Mutex<Files>,
}

impl QuestionAttachments {
    fn inner(&self) -> MutexGuard<'_, Files> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl QuestionAttachments {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Default::default()
    }

    /// A picker or a paste may still read data: Submit waits.
    pub fn begin_upload(&self, request_id: String) {
        *self.inner().uploads.entry(request_id).or_default() += 1;
    }

    pub fn end_upload(&self, request_id: String) {
        let uploads = &mut self.inner().uploads;
        if let Some(n) = uploads.get_mut(&request_id) {
            *n -= 1;
            if *n == 0 {
                uploads.remove(&request_id);
            }
        }
    }

    pub fn is_uploading(&self, request_id: String) -> bool {
        self.inner().uploads.contains_key(&request_id)
    }

    pub fn attachments(&self, request_id: String) -> Vec<TurnAttachment> {
        self.inner()
            .drafts
            .get(&request_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Adds what fits under 100 files; answers how many were refused.
    pub fn append(&self, request_id: String, files: Vec<TurnAttachment>) -> u32 {
        let mut inner = self.inner();
        let list = inner.drafts.entry(request_id).or_default();
        let room = MAX_FILES.saturating_sub(list.len());
        let refused = files.len().saturating_sub(room);
        list.extend(files.into_iter().take(room));
        refused as u32
    }

    pub fn remove(&self, request_id: String, hash_blake3: String) {
        if let Some(list) = self.inner().drafts.get_mut(&request_id) {
            list.retain(|f| f.hash_blake3 != hash_blake3);
        }
    }

    /// Takes the files when the answer is sent.
    pub fn take(&self, request_id: String) -> Vec<TurnAttachment> {
        self.inner().drafts.remove(&request_id).unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn question(extra: serde_json::Value) -> UserInputQuestion {
        let mut q = json!({"id": "q", "question": "Which?", "options": [
            {"label": " Red ", "description": "Red"}, {"label": "Blue", "value": "b", "description": "Blue"}, {"label": "Green"}]});
        q.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        serde_json::from_value(q).unwrap()
    }
    fn picks(values: &[&str]) -> UserInputDraft {
        UserInputDraft {
            selected: values.iter().map(|v| v.to_string()).collect(),
            custom: None,
        }
    }
    fn typed(text: &str) -> UserInputDraft {
        UserInputDraft {
            selected: vec!["b".into()],
            custom: Some(text.into()),
        }
    }
    fn text(t: &str) -> Option<UserInputAnswer> {
        Some(UserInputAnswer::Text { text: t.into() })
    }
    fn choices(v: &[&str]) -> Option<UserInputAnswer> {
        Some(UserInputAnswer::Choices {
            values: v.iter().map(|s| s.to_string()).collect(),
        })
    }

    /// Written from `PendingUserInput.answer`.
    #[test]
    fn single_choice() {
        let q = question(json!({}));
        assert_eq!(q.answer(None), None);
        assert_eq!(q.answer(Some(&picks(&["b", "Red"]))), text("b"));
        assert_eq!(q.answer(Some(&picks(&["Red"]))), text("Red"));
        // `Blue` has a value: its label names nothing.
        assert_eq!(q.answer(Some(&picks(&["Blue"]))), None);
        assert_eq!(q.answer(Some(&typed(" mine "))), text("mine"));
        assert_eq!(q.answer(Some(&typed(" "))), text("b"));
        let closed = question(json!({"allow_custom_answer": false}));
        assert_eq!(closed.answer(Some(&typed("mine"))), text("b"));
        // A text the agent proposed is sent as it is, spaces included.
        let initial = question(json!({"initial_answer": "x"}));
        assert_eq!(initial.answer(Some(&typed(" y "))), text(" y "));
        let free = question(json!({"options": [], "required": false}));
        assert_eq!(free.answer(None), text(""));
    }

    #[test]
    fn multiple_choice() {
        let q = question(json!({"multi_select": true}));
        assert_eq!(q.answer(None), choices(&[]));
        assert_eq!(
            q.answer(Some(&picks(&["Green", "b", "Green", "gone"]))),
            choices(&["Green", "b"])
        );
        let required = question(json!({"multi_select": true, "required": true}));
        assert_eq!(required.answer(None), None);
        assert_eq!(required.answer(Some(&typed("mine"))), text("mine"));
        let two = question(json!({"multi_select": true, "required": true, "min_selections": 2}));
        assert_eq!(two.answer(Some(&picks(&["b"]))), None);
        assert_eq!(two.answer(Some(&typed("mine"))), None);
        assert_eq!(
            two.answer(Some(&picks(&["b", "Red"]))),
            choices(&["b", "Red"])
        );
    }

    /// Written from `toggle` and `setCustom`.
    #[test]
    fn taps_and_typing_change_the_draft() {
        let q = question(json!({"multi_select": true}));
        let d = toggle_question_option(q.clone(), Some(picks(&["b"])), "Red".into());
        assert_eq!(d.selected, ["b", "Red"]);
        assert_eq!(
            toggle_question_option(q.clone(), Some(d), "b".into()).selected,
            ["Red"]
        );
        let one = question(json!({}));
        let d = toggle_question_option(one.clone(), Some(picks(&["Red"])), "b".into());
        assert_eq!(
            (d.selected.as_slice(), d.custom.as_deref()),
            (&["b".to_string()][..], Some(""))
        );
        // A second tap keeps the choice.
        assert_eq!(
            toggle_question_option(one.clone(), Some(d.clone()), "b".into()).selected,
            ["b"]
        );
        assert_eq!(
            toggle_question_option(one.clone(), Some(d.clone()), "gone".into()),
            d
        );
        assert!(
            set_question_text(one.clone(), Some(d.clone()), "x".into())
                .selected
                .is_empty()
        );
        assert_eq!(
            set_question_text(one, Some(d.clone()), " ".into()).selected,
            ["b"]
        );
        let closed = question(json!({"allow_custom_answer": false}));
        assert_eq!(set_question_text(closed, Some(d.clone()), "x".into()), d);
    }

    fn three() -> Vec<UserInputQuestion> {
        ["a", "b", "c"]
            .iter()
            .map(|id| UserInputQuestion {
                id: id.to_string(),
                ..question(json!({}))
            })
            .collect()
    }

    /// Written from `QuestionFormCard`.
    #[test]
    fn the_form_moves_to_the_next_question_and_submits_when_complete() {
        let mut qs = three();
        let mut drafts = HashMap::from([("b".to_string(), picks(&["b"]))]);
        assert_eq!(next_question(qs.clone(), drafts.clone(), 1), Some(2));
        assert_eq!(next_question(qs.clone(), drafts.clone(), 0), None);
        let f = question_form(qs.clone(), drafts.clone());
        assert_eq!(
            (f.progress.as_deref(), f.can_submit),
            (Some("1 of 3 answered"), false)
        );
        assert_eq!(f.submit_label, "Submit answers");
        assert!(f.questions[1].options[1].selected && !f.questions[0].options[1].selected);
        assert_eq!(
            f.questions[0].options[0].description.as_deref(),
            Some("Red")
        );
        assert_eq!(f.questions[0].options[1].description, None);
        drafts.insert("c".into(), typed("mine"));
        assert!(!question_form(qs.clone(), drafts.clone()).questions[2].options[1].selected);
        assert_eq!(next_question(qs.clone(), drafts.clone(), 2), Some(0));
        qs[0].required = Some(false);
        assert_eq!(next_question(qs.clone(), drafts.clone(), 2), None);
        assert!(question_form(qs.clone(), drafts.clone()).can_submit);
        let command = answer_questions_command("t".into(), "r".into(), qs, drafts).unwrap();
        let v: serde_json::Value = serde_json::from_str(&command).unwrap();
        assert_eq!(v["answers"], json!({"b": "b", "c": "mine"}));
        serde_json::from_value::<fondation_protocol::OrchestrationCommand>(v).unwrap();
        for c in [
            answer_question_command("t".into(), "r".into(), "x".into(), vec![]),
            dismiss_questions_command("t".into(), "r".into()),
        ] {
            serde_json::from_str::<fondation_protocol::OrchestrationCommand>(&c).unwrap();
        }
    }

    #[test]
    fn refusals_have_a_text() {
        let f = |s, b: &str| question_answer_failure(s, b.into());
        assert_eq!(f(200, ""), None);
        assert_eq!(
            f(0, "").as_deref(),
            Some("The connection to the host was lost.")
        );
        assert_eq!(f(400, "").as_deref(), Some("Could not submit answers."));
        assert_eq!(f(400, "Missing b").as_deref(), Some("Missing b"));
    }

    /// Written from `MobileUserInputCard`.
    #[test]
    fn the_single_question_card_joins_the_options_in_their_order() {
        let answer = |multi, picked: &[&str], custom: &str| {
            let s = |l: &[&str]| l.iter().map(|x| x.to_string()).collect::<Vec<_>>();
            single_question_answer(s(&["1", "2", "3"]), multi, s(picked), custom.into())
        };
        assert_eq!(answer(true, &["3", "1"], " ").as_deref(), Some("1, 3"));
        assert_eq!(answer(true, &["3"], " own ").as_deref(), Some("own"));
        assert_eq!(answer(false, &["2"], "").as_deref(), Some("2"));
        assert_eq!(answer(true, &[], ""), None);
    }

    /// Written from `QuestionFormSummary`.
    #[test]
    fn answered_forms_say_how_they_closed() {
        let form = |answer: Option<&str>, answers: serde_json::Value| {
            let kind = json!({"questions": [{"id":"a","question":"A?"},{"id":"b","header":"H","question":"B?"}],
                "answer": answer, "answers": answers});
            answered_form(kind.to_string()).unwrap()
        };
        let f = form(None, json!({"a": "x", "b": []}));
        assert_eq!(
            (f.header.as_str(), f.outcome),
            ("Answered 2 questions", None)
        );
        assert_eq!(f.questions[1].answer.as_deref(), Some("None selected"));
        let f = form(Some(DISMISSED), json!({}));
        assert_eq!(f.header, "2 questions · Skipped");
        assert_eq!(f.questions[0].answer.as_deref(), Some("\u{2014}"));
        assert_eq!(
            form(Some(CLOSED), json!(null)).outcome.as_deref(),
            Some("Closed without an answer")
        );
        let f = form(Some("Use A"), json!({}));
        assert_eq!(
            (f.outcome.as_deref(), f.chat_answer.as_deref()),
            (Some(IN_CHAT), Some("Use A"))
        );
        assert_eq!(
            form(Some("ok"), json!({"a": ["x", "y"]})).questions[0]
                .answer
                .as_deref(),
            Some("x, y")
        );
        let one =
            answered_form(json!({"questions":[{"id":"a","question":"A?"}]}).to_string()).unwrap();
        assert_eq!(one.header, "Answered question");
    }

    /// Written from `QuestionAnswerAttachments`.
    #[test]
    fn files_wait_for_their_answer() {
        let f = QuestionAttachments::new();
        let file = |h: &str| TurnAttachment {
            hash_blake3: h.into(),
            filename: "f".into(),
            mime: "m".into(),
            size_bytes: 1,
        };
        let r = || "r".to_string();
        assert_eq!(f.append(r(), vec![file("a"); 99]), 0);
        assert_eq!(f.append(r(), vec![file("b"), file("c"), file("d")]), 2);
        f.remove(r(), "a".into());
        assert_eq!(f.take(r()), [file("b")]);
        assert!(f.attachments(r()).is_empty());
        f.begin_upload(r());
        f.begin_upload(r());
        f.end_upload(r());
        assert!(f.is_uploading(r()));
        f.end_upload(r());
        f.end_upload(r());
        assert!(!f.is_uploading(r()));
    }
}
