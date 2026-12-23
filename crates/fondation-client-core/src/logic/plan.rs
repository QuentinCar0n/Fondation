//! A call to the daemon as data: the app gives it to `FondationClient::request` with
//! `any_status`, then hands the status and the body to the function that reads the answer.
//! Status 0 stands for no answer, with the text of the transport error as the body.

use serde::de::DeserializeOwned;
use serde_json::Value;

use super::error::LogicError;
use super::swift;
use crate::request::{QueryItem, RequestMethod};

/// The default time of the Apple store.
pub(crate) const DEFAULT_MS: u64 = 15_000;

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct CallPlan {
    pub method: RequestMethod,
    pub path: String,
    pub query: Vec<QueryItem>,
    /// A JSON document.
    pub body: Option<String>,
    pub timeout_ms: u64,
}

/// The body may hold a key or a token: it never goes to a log.
impl std::fmt::Debug for CallPlan {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CallPlan")
            .field("method", &self.method)
            .field("path", &self.path)
            .field("query", &self.query)
            .field("body_bytes", &self.body.as_ref().map(String::len))
            .field("timeout_ms", &self.timeout_ms)
            .finish()
    }
}

impl CallPlan {
    pub(crate) fn new(method: RequestMethod, path: impl Into<String>) -> Self {
        CallPlan {
            method,
            path: path.into(),
            query: vec![],
            body: None,
            timeout_ms: DEFAULT_MS,
        }
    }

    pub(crate) fn get(path: impl Into<String>) -> Self {
        Self::new(RequestMethod::Get, path)
    }

    pub(crate) fn post(path: impl Into<String>, body: Value) -> Self {
        Self::new(RequestMethod::Post, path).body(body)
    }

    pub(crate) fn body(mut self, body: Value) -> Self {
        self.body = Some(body.to_string());
        self
    }

    pub(crate) fn query(mut self, name: &str, value: impl Into<String>) -> Self {
        self.query.push(QueryItem {
            name: name.into(),
            value: value.into(),
        });
        self
    }

    /// The query item, when there is a value.
    pub(crate) fn maybe(self, name: &str, value: Option<impl Into<String>>) -> Self {
        match value {
            Some(v) => self.query(name, v),
            None => self,
        }
    }

    pub(crate) fn seconds(mut self, s: u64) -> Self {
        self.timeout_ms = s * 1000;
        self
    }
}

pub(crate) fn is_ok(status: u16) -> bool {
    (200..300).contains(&status)
}

/// The JSON of an answer as a record.
pub(crate) fn read<T: DeserializeOwned>(json: &str) -> Result<T, LogicError> {
    serde_json::from_str(json).map_err(LogicError::json)
}

/// The trimmed text of a refusal, else `fallback`.
pub(crate) fn refusal(body: &str, fallback: &str) -> String {
    match swift::trim(body) {
        "" => fallback.into(),
        text => text.into(),
    }
}

/// The body as it came, else `HTTP <status>`: what most Swift clients show.
pub(crate) fn body_or_http(status: u16, body: &str) -> String {
    if body.is_empty() {
        format!("HTTP {status}")
    } else {
        body.into()
    }
}

/// A path segment made of text the app does not control.
pub(crate) fn segment(s: &str) -> String {
    super::percent::encode(s, "-._~!$&'()*+,;=:@")
}

/// `n.formatted()` in English: thousands separated by commas.
pub(crate) fn grouped(n: i64) -> String {
    let digits = n.unsigned_abs().to_string();
    let mut out = String::from(if n < 0 { "-" } else { "" });
    for (i, d) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(d);
    }
    out
}

/// "1 file", "1,234 files".
pub(crate) fn counted(n: usize, one: &str, many: &str) -> String {
    format!("{n} {}", if n == 1 { one } else { many })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_and_segments() {
        assert_eq!(grouped(0), "0");
        assert_eq!(grouped(999), "999");
        assert_eq!(grouped(1234), "1,234");
        assert_eq!(grouped(-1_234_567), "-1,234,567");
        assert_eq!(segment("a b/c?é"), "a%20b%2Fc%3F%C3%A9");
        assert_eq!(counted(1, "file", "files"), "1 file");
        assert_eq!(body_or_http(502, ""), "HTTP 502");
        assert_eq!(refusal(" no \n", "x"), "no");
    }
}
