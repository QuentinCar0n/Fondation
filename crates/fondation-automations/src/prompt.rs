//! The agent's instructions for one issue (SPEC section 5).

use std::path::Path;

use crate::host::{ProjectInfo, ProjectKind};

pub struct PromptInput<'a> {
    pub project: &'a ProjectInfo,
    pub number: u64,
    pub title: &'a str,
    pub url: &'a str,
    pub summary_path: &'a Path,
    pub evidence_dir: &'a Path,
}

fn evidence_hint(kind: ProjectKind) -> &'static str {
    // Neither Xcode nor a simulator on Windows.
    let kind = match kind {
        ProjectKind::Apple if cfg!(windows) => ProjectKind::Other,
        k => k,
    };
    match kind {
        ProjectKind::Apple => {
            "This is an Apple project. If the bug is visible in the UI and you can build and run \
             the app, capture the screen BEFORE your fix and AFTER it: iOS with \
             `xcrun simctl io booted screenshot <file>` on a booted simulator, a Mac app with \
             `screencapture -x -o -l <windowid> <file>` (or `screencapture -x <file>`)."
        }
        ProjectKind::Web => {
            "This is a web project. If the bug is visible in the UI and you can start the dev \
             server, capture the page BEFORE your fix and AFTER it with a headless browser, and \
             put the local URL of the page in `preview_url`."
        }
        ProjectKind::Other => {
            "If the bug is visible in a UI you can run, capture it BEFORE and AFTER your fix; \
             otherwise skip screenshots."
        }
    }
}

pub fn build(i: &PromptInput<'_>) -> String {
    format!(
        "You are Fondation's nightly issue fixer. Nobody is watching: work autonomously, never ask \
questions, and stop when done.\n\n\
ISSUE: #{number} \"{title}\" in {repo}\n{url}\n\n\
You are in a fresh git worktree of the project, on a new branch made for this fix.\n\n\
Do exactly this, in order:\n\
1. Read the issue and its comments: `gh issue view {number} --comments`.\n\
2. Reproduce the problem (a failing test is the best reproduction). Find the root cause; fix \
the cause, not the symptom.\n\
3. Make the smallest correct change. Follow the project's style and conventions (read its \
README / CLAUDE.md / AGENTS.md / CONTRIBUTING.md if present).\n\
4. Add or adjust tests that fail before the fix and pass after it.\n\
5. Run the project's test suite (the relevant packages at least) and make sure nothing fails.\n\
6. Evidence: {hint} Save PNG files named `before-<n>.png` and `after-<n>.png` in \
`{evidence}` (outside the repository). Never put screenshots in the repository.\n\
7. Do NOT commit, push, open a pull request, comment on GitHub, merge, or touch any other \
branch: Fondation does that after you.\n\n\
If you cannot fix it (missing secret, access, hardware, a product decision), stop and say so \
with status \"blocked\" and the reason. If you tried and failed, use status \"failed\".\n\n\
FINALLY write this JSON summary to `{summary}` AND repeat it at the very end of your last \
message in a ```json fenced block:\n\
```json\n\
{{\n  \"status\": \"fixed | blocked | failed\",\n  \"cause\": \"one or two sentences: the root cause\",\n  \
\"changes\": [{{\"file\": \"path\", \"what\": \"what changed and why\"}}],\n  \
\"tests\": {{\"command\": \"the exact command\", \"passed\": 0, \"failed\": 0, \"total\": 0, \"notes\": \"\"}},\n  \
\"risk\": \"low | medium | high\",\n  \"risk_notes\": \"what could break\",\n  \
\"flow\": [{{\"label\": \"component\", \"changed\": false, \"note\": \"\"}}],\n  \
\"blocked_reason\": \"\",\n  \"preview_url\": \"\",\n  \"pr_title\": \"short imperative title\"\n}}\n\
```\n\
`flow` is 2 to 5 components the data goes through, in order, with `changed: true` on the ones \
you modified (it becomes the report's diagram).",
        number = i.number,
        title = i.title.replace('"', "'"),
        repo = i.project.repo.as_deref().unwrap_or(&i.project.name),
        url = i.url,
        hint = evidence_hint(i.project.kind),
        evidence = i.evidence_dir.display(),
        summary = i.summary_path.display(),
    )
}

/// Second try: the same thread, told why the first one did not count.
pub fn retry(reason: &str, summary_path: &Path) -> String {
    format!(
        "Your previous attempt did not produce a verified fix: {reason}.\n\
Try again: find what was missed, fix it, run the tests again. Same rules as before (no commit, \
no push). Write the JSON summary again to `{}` and at the end of your message.",
        summary_path.display()
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn prompt_names_the_issue_paths_and_the_rules() {
        let p = ProjectInfo {
            id: "p".into(),
            name: "app".into(),
            root: PathBuf::from("/r"),
            repo: Some("o/app".into()),
            default_branch: Some("main".into()),
            kind: ProjectKind::Apple,
        };
        let s = build(&PromptInput {
            project: &p,
            number: 212,
            title: "Ring \"0%\"",
            url: "https://github.com/o/app/issues/212",
            summary_path: Path::new("/d/summary.json"),
            evidence_dir: Path::new("/d/evidence"),
        });
        for needle in [
            "#212",
            "o/app",
            "/d/summary.json",
            "/d/evidence",
            "Do NOT commit",
            "```json",
        ] {
            assert!(s.contains(needle), "missing {needle}");
        }
        // No simulator on Windows: the general hint there.
        assert_eq!(s.contains("simctl"), !cfg!(windows));
    }
}
