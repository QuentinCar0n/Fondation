//! The structured summary the agent writes at the end of each try (SPEC section 5).

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum SummaryStatus {
    Fixed,
    Blocked,
    #[default]
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Change {
    pub file: String,
    pub what: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct TestResult {
    pub command: String,
    pub passed: u64,
    pub failed: u64,
    pub total: u64,
    pub notes: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct FlowNode {
    pub label: String,
    pub changed: bool,
    /// Short second line under the label ("waits for connected").
    pub note: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct FixSummary {
    pub status: SummaryStatus,
    pub cause: String,
    pub changes: Vec<Change>,
    pub tests: TestResult,
    pub risk: String,
    pub risk_notes: String,
    pub flow: Vec<FlowNode>,
    pub blocked_reason: String,
    pub preview_url: String,
    pub pr_title: String,
}

impl FixSummary {
    /// A try counts as a fix only when the agent says so and no test failed.
    pub fn is_verified_fix(&self) -> bool {
        self.status == SummaryStatus::Fixed && self.tests.failed == 0
    }

    /// Why a try did not count, for the next try's prompt and the log.
    pub fn failure_reason(&self) -> String {
        match self.status {
            SummaryStatus::Fixed if self.tests.failed > 0 => format!(
                "{} of {} tests still fail ({})",
                self.tests.failed,
                self.tests.total.max(self.tests.failed),
                if self.tests.notes.is_empty() {
                    self.tests.command.as_str()
                } else {
                    self.tests.notes.as_str()
                }
            ),
            SummaryStatus::Fixed => String::new(),
            SummaryStatus::Blocked => format!("blocked: {}", self.blocked_reason),
            SummaryStatus::Failed => {
                if self.cause.is_empty() {
                    "the agent could not fix the issue".into()
                } else {
                    format!("the agent could not fix the issue: {}", self.cause)
                }
            }
        }
    }
}

/// Finds the summary in the agent's last message: the last ```json fenced block that parses,
/// else the last `{...}` object in the text.
pub fn parse_from_message(text: &str) -> Option<FixSummary> {
    let mut found = None;
    let mut rest = text;
    while let Some(start) = rest.find("```json") {
        let after = &rest[start + 7..];
        let Some(end) = after.find("```") else { break };
        if let Ok(s) = serde_json::from_str::<FixSummary>(after[..end].trim()) {
            found = Some(s);
        }
        rest = &after[end + 3..];
    }
    if found.is_some() {
        return found;
    }
    let start = text.rfind("{\"status\"").or_else(|| text.find('{'))?;
    let end = text.rfind('}')?;
    (end > start)
        .then(|| serde_json::from_str(&text[start..=end]).ok())
        .flatten()
}

pub fn parse_file(text: &str) -> Option<FixSummary> {
    serde_json::from_str(text.trim()).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn last_fenced_block_wins() {
        let msg = "first\n```json\n{\"status\":\"failed\"}\n```\nthen\n```json\n{\"status\":\"fixed\",\"cause\":\"c\",\"tests\":{\"passed\":3,\"total\":3}}\n```";
        let s = parse_from_message(msg).unwrap();
        assert_eq!(s.status, SummaryStatus::Fixed);
        assert!(s.is_verified_fix());
    }

    #[test]
    fn bare_object_is_accepted_and_failing_tests_are_not_a_fix() {
        let s = parse_from_message(
            "Done. {\"status\":\"fixed\",\"tests\":{\"failed\":2,\"total\":10,\"command\":\"cargo test\"}}",
        )
        .unwrap();
        assert!(!s.is_verified_fix());
        assert!(s.failure_reason().contains("2 of 10"));
    }

    #[test]
    fn garbage_gives_none() {
        assert!(parse_from_message("no summary here").is_none());
    }
}
