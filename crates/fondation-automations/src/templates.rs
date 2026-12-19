//! Template gallery (SPEC section 8.1): one working template, the others "coming soon".

use serde::Serialize;

use crate::model::AutomationTemplate;

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct TemplateInfo {
    pub id: AutomationTemplate,
    pub name: &'static str,
    pub summary: &'static str,
    /// Short "trigger · output" line under the card.
    pub meta: &'static str,
    /// Glyph shown on the card and the sidebar row.
    pub glyph: &'static str,
    /// Two hex colors of the glyph's gradient (the same on light and dark).
    pub tint: [&'static str; 2],
    /// False: shown as "Coming soon", creation refused.
    pub available: bool,
}

pub fn gallery() -> Vec<TemplateInfo> {
    vec![
        TemplateInfo {
            id: AutomationTemplate::NightlyIssueFixer,
            name: "Nightly issue fixer",
            summary: "Tagged GitHub issues fixed one by one at night, draft PR + PDF report each.",
            meta: "GitHub · schedule · PDF",
            glyph: "🌙",
            tint: ["#1e3a8a", "#7c3aed"],
            available: true,
        },
        TemplateInfo {
            id: AutomationTemplate::CiFailureTriage,
            name: "CI failure triage",
            summary: "When CI goes red, find the cause, propose a fix, post a short report on the PR.",
            meta: "GitHub webhook · PR comment",
            glyph: "⚠︎",
            tint: ["#7c2d12", "#9a3412"],
            available: false,
        },
        TemplateInfo {
            id: AutomationTemplate::MorningPrDigest,
            name: "Morning PR digest",
            summary: "Every morning: open PRs, reviews waiting on you, stale branches.",
            meta: "Schedule · Today / iMessage",
            glyph: "☀︎",
            tint: ["#064e3b", "#065f46"],
            available: false,
        },
        TemplateInfo {
            id: AutomationTemplate::WeeklyDepsUpdate,
            name: "Weekly deps update",
            summary: "Bump dependencies, run tests, open one PR with a changelog.",
            meta: "Weekly · PR",
            glyph: "⟳",
            tint: ["#3f3f46", "#52525b"],
            available: false,
        },
        TemplateInfo {
            id: AutomationTemplate::ReleaseNotes,
            name: "Release notes",
            summary: "On a tag, write notes from merged PRs with screenshots.",
            meta: "Git tag · PDF / Markdown",
            glyph: "◎",
            tint: ["#831843", "#9d174d"],
            available: false,
        },
        TemplateInfo {
            id: AutomationTemplate::Blank,
            name: "Blank automation",
            summary: "Trigger → steps → output, built with the same blocks.",
            meta: "Custom",
            glyph: "＋",
            tint: ["#27272a", "#3f3f46"],
            available: false,
        },
    ]
}

pub fn info(t: AutomationTemplate) -> TemplateInfo {
    gallery()
        .into_iter()
        .find(|i| i.id == t)
        .expect("every template is in the gallery")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_nightly_fixer_is_available() {
        let g = gallery();
        assert_eq!(g.len(), 6);
        let available: Vec<_> = g.iter().filter(|t| t.available).map(|t| t.id).collect();
        assert_eq!(available, [AutomationTemplate::NightlyIssueFixer]);
    }
}
