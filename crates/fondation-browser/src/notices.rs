//! What a tab tells the daemon: dialogs, file pickers, downloads, menus, and what it needs from a
//! person.

use std::collections::BTreeMap;

use serde::Serialize;
use serde_json::Value;

use crate::page::{Notice, Page};

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct DialogInfo {
    #[serde(rename = "dialogId")]
    pub dialog_id: String,
    /// "alert" | "confirm" | "prompt" | "beforeunload" | "auth"
    #[serde(rename = "type")]
    pub kind: String,
    pub message: String,
    #[serde(rename = "defaultValue")]
    pub default_value: String,
    #[serde(rename = "authChallengeId", skip_serializing_if = "Option::is_none")]
    pub auth_challenge_id: Option<String>,
    /// The origin that asks for a user name and a password, when it is the page itself.
    #[serde(skip)]
    pub page_origin: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct FileChooserInfo {
    pub id: String,
    pub multiple: bool,
    pub accept: String,
    #[serde(skip)]
    pub backend_node_id: i64,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct DownloadInfo {
    pub id: String,
    #[serde(rename = "fileName")]
    pub file_name: String,
    pub path: String,
    #[serde(rename = "sizeBytes")]
    pub size_bytes: u64,
    pub url: String,
    #[serde(rename = "completedAt")]
    pub completed_at: String,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct SelectMenuInfo {
    pub id: String,
    pub options: Vec<Value>,
    #[serde(rename = "selectedIndex")]
    pub selected_index: i64,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// EXTRA Fondation: what the page asks a person for (captcha, password, two_factor, dialog).
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct InterventionInfo {
    /// Of the page and of its frames.
    pub reasons: Vec<String>,
    pub url: String,
    pub title: String,
    /// The first look at a document that asks for a password.
    #[serde(skip)]
    pub loaded: bool,
    /// The look after a form with a password was sent, and the page still asks for one.
    #[serde(skip)]
    pub submitted: bool,
    /// `loaded`, in a page that was opened by its address.
    #[serde(skip)]
    pub opened: bool,
}

/// What each document of the tab asks for, by its script context. Contexts end with their document.
#[derive(Debug, Default)]
pub struct Needs(BTreeMap<i64, Document>);

#[derive(Debug)]
struct Document {
    top: bool,
    reasons: Vec<String>,
}

impl Needs {
    fn joined(&self) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for reason in self.0.values().flat_map(|d| &d.reasons) {
            if !out.contains(reason) {
                out.push(reason.clone());
            }
        }
        // The same needs give the same card, whichever frame spoke first.
        out.sort();
        out
    }

    /// The document of `context` is gone. True when a frame took a need with it: the page stays.
    fn end(&mut self, context: i64) -> bool {
        self.0
            .remove(&context)
            .is_some_and(|d| !d.top && !d.reasons.is_empty())
    }
}

impl Page {
    /// A document said what it needs from a person.
    pub(crate) fn document_needs(&self, context: i64, v: &Value) {
        let text = |k: &str| v[k].as_str().unwrap_or_default().to_string();
        let top = v["top"] != false;
        let reasons: Vec<String> = v["reasons"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|r| r.as_str().map(String::from))
            .collect();
        let password = reasons.iter().any(|r| r == "password");
        let mut st = self.state.lock();
        st.needs.0.insert(context, Document { top, reasons });
        let loaded = password && v["loaded"] == true;
        let mut info = InterventionInfo {
            reasons: st.needs.joined(),
            url: st.url.clone(),
            title: st.title.clone(),
            loaded,
            submitted: password && v["submitted"] == true,
            opened: loaded && std::mem::take(&mut st.opened),
        };
        if top {
            info.url = text("url");
            info.title = text("title");
            if !info.title.is_empty() {
                st.title = info.title.clone();
            }
        }
        st.intervention = Some(info.clone());
        drop(st);
        self.notify(Notice::Intervention(info));
    }

    /// A script context ended (`None`: all of them).
    pub(crate) fn context_ended(&self, context: Option<i64>) {
        let mut st = self.state.lock();
        let Some(context) = context else {
            st.needs = Needs::default();
            return;
        };
        if !st.needs.end(context) {
            return;
        }
        let info = InterventionInfo {
            reasons: st.needs.joined(),
            url: st.url.clone(),
            title: st.title.clone(),
            loaded: false,
            submitted: false,
            opened: false,
        };
        st.intervention = Some(info.clone());
        drop(st);
        self.notify(Notice::Intervention(info));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_frame_does_not_answer_for_the_page() {
        let mut needs = Needs::default();
        let doc = |top: bool, reasons: &[&str]| Document {
            top,
            reasons: reasons.iter().map(|r| r.to_string()).collect(),
        };
        needs.0.insert(1, doc(true, &["password"]));
        needs.0.insert(2, doc(false, &[]));
        assert_eq!(needs.joined(), ["password"]);
        needs.0.insert(3, doc(false, &["captcha", "password"]));
        assert_eq!(needs.joined(), ["captcha", "password"]);
        // An empty frame changes nothing, a frame with a need takes it away.
        assert!(!needs.end(2));
        assert!(needs.end(3));
        assert_eq!(needs.joined(), ["password"]);
        // The page itself is followed by the next one, which speaks for itself.
        assert!(!needs.end(1));
        assert!(needs.joined().is_empty());
    }
}
