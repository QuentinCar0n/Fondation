//! Claude CLI session helpers.
//!
//! - Whether a `--resume` target still exists. The CLI keeps each session as
//!   `<CLAUDE_CONFIG_DIR>/projects/<encoded cwd>/<session id>.jsonl`. A thread whose session was
//!   made under another account (another `CLAUDE_CONFIG_DIR`), or whose transcript was cleaned up,
//!   cannot be resumed: `claude --resume <id>` prints "No conversation found with session ID" and
//!   exits 1 on every new message. The adapter then starts a fresh session and replays the conversation.
//! - The error of a failed run: the CLI's own text (result `errors`, else the stderr tail) sorted
//!   into a known cause (not signed in, rate limit, rejected option, unknown model, permission
//!   prompt tool, network) with a plain reason, and the exit code plus stderr tail kept as detail.
//!   Never a generic "exited with non-zero status".
//! - The environment a turn inherits: the daemon's own `CLAUDE_CONFIG_DIR` never picks the
//!   account (a daemon started from a Claude Code shell would otherwise write the default
//!   instance's sessions into that shell's account folder).

use std::path::{Path, PathBuf};

use serde_json::Value;
use tokio::io::AsyncReadExt;

/// Bytes of stderr kept for the error message.
pub const STDERR_TAIL_BYTES: usize = 8 * 1024;
/// Characters of the CLI's own line kept in a reason that has no known cause.
const REASON_MAX_CHARS: usize = 300;
/// Lines of stderr kept in the technical detail.
const DETAIL_MAX_LINES: usize = 40;
/// Characters of technical detail kept (the end of stderr is the useful part).
const DETAIL_MAX_CHARS: usize = 4000;

/// Variables of the daemon's own environment a `claude` child must not inherit: the account
/// folder and the nested-session markers of a Claude Code shell the daemon may have been
/// started from. The instance's account comes from its own settings, nothing else.
pub const INHERITED_ENV_REMOVED: [&str; 3] =
    ["CLAUDE_CONFIG_DIR", "CLAUDE_CODE_ENTRYPOINT", "CLAUDECODE"];

/// `startup_failure_reason` of a result whose `--resume` target does not exist.
const RESUME_NOT_FOUND_REASON: &str = "resume_target_not_found";
/// CLI text for the same failure (stderr and result `errors`).
const RESUME_NOT_FOUND_TEXT: &str = "no conversation found with session id";

/// Config folder the Claude CLI reads for a turn: `CLAUDE_CONFIG_DIR` from the instance's
/// environment variables, else the instance's account folder, else `~/.claude`. The daemon's own
/// `CLAUDE_CONFIG_DIR` is never used: the child does not inherit it ([`INHERITED_ENV_REMOVED`]).
pub fn claude_config_root(
    turn_env: &[(String, String)],
    instance_config_dir: Option<&Path>,
) -> Option<PathBuf> {
    if let Some((_, v)) = turn_env
        .iter()
        .rev()
        .find(|(k, v)| k == "CLAUDE_CONFIG_DIR" && !v.trim().is_empty())
    {
        return Some(expand_home(v.trim()));
    }
    if let Some(d) = instance_config_dir {
        return Some(d.to_path_buf());
    }
    fondation_platform::paths::home_dir().map(|h| h.join(".claude"))
}

/// `~/` at the start of a configured path expands to `$HOME`.
pub(crate) fn expand_home(raw: &str) -> PathBuf {
    if let Some(rest) = fondation_platform::paths::strip_home_prefix(raw)
        && let Some(home) = fondation_platform::paths::home_dir()
    {
        return home.join(rest);
    }
    PathBuf::from(raw)
}

/// `Some(true)` when `<root>/projects/*/<session_id>.jsonl` exists, `Some(false)` when the
/// `projects` folder is readable and holds no such transcript, `None` when it cannot be told
/// (no `projects` folder, unreadable, odd session id): the caller then keeps `--resume`.
pub fn session_transcript_exists(root: &Path, session_id: &str) -> Option<bool> {
    let sid = session_id.trim();
    if sid.is_empty()
        || !sid
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return None;
    }
    let file = format!("{sid}.jsonl");
    let entries = std::fs::read_dir(root.join("projects")).ok()?;
    for entry in entries.flatten() {
        if entry.path().join(&file).is_file() {
            return Some(true);
        }
    }
    Some(false)
}

/// A `result` line (or CLI text) saying the `--resume` session does not exist.
pub fn is_resume_not_found(result: &Value) -> bool {
    if result.get("startup_failure_reason").and_then(Value::as_str) == Some(RESUME_NOT_FOUND_REASON)
    {
        return true;
    }
    result_error_text(result).is_some_and(|t| text_says_resume_not_found(&t))
}

pub fn text_says_resume_not_found(text: &str) -> bool {
    text.to_ascii_lowercase().contains(RESUME_NOT_FOUND_TEXT)
}

/// Error text of an `is_error` result: its `errors` list, else its `result` string.
pub fn result_error_text(result: &Value) -> Option<String> {
    let from_errors = result
        .get("errors")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|e| {
                    e.as_str()
                        .map(str::to_string)
                        .or_else(|| e.get("message").and_then(Value::as_str).map(str::to_string))
                })
                .filter(|s| !s.trim().is_empty())
                .collect::<Vec<_>>()
                .join("\n")
        })
        .filter(|s| !s.trim().is_empty());
    from_errors.or_else(|| {
        result
            .get("result")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    })
}

/// Unix time (ms) a usage limit lifts, read from the CLI's text: `...limit reached|<epoch>`
/// (seconds or ms). `None` when the text names no time: the caller must not schedule a resume.
pub fn usage_limit_reset_ms(text: &str, now_ms: i64) -> Option<i64> {
    let (_, tail) = text.rsplit_once('|')?;
    let digits: String = tail
        .trim()
        .chars()
        .take_while(char::is_ascii_digit)
        .collect();
    reset_epoch_ms(digits.parse::<i64>().ok()?, now_ms)
}

/// Unix time (ms) of a `rate_limit_event` line's `resetsAt` (seconds or ms), when its status
/// says the account is blocked.
pub fn rate_limit_event_reset_ms(line: &Value, now_ms: i64) -> Option<i64> {
    if line.get("type").and_then(Value::as_str) != Some("rate_limit_event") {
        return None;
    }
    let info = line.get("rate_limit_info")?;
    if info.get("status").and_then(Value::as_str) != Some("rejected") {
        return None;
    }
    reset_epoch_ms(info.get("resetsAt").and_then(Value::as_i64)?, now_ms)
}

/// An epoch in seconds or ms as ms, kept only when it is not in the past.
fn reset_epoch_ms(raw: i64, now_ms: i64) -> Option<i64> {
    let ms = if raw > 100_000_000_000 {
        raw
    } else {
        raw.checked_mul(1000)?
    };
    (ms > now_ms - 60_000).then_some(ms)
}

/// What a `claude -p --resume <id> /compact` run printed: the compaction boundary (tokens before
/// and, when the CLI says it, after), the session id and the result.
#[derive(Debug, Default)]
pub struct CompactScan {
    pub tokens_before: Option<u64>,
    pub tokens_after: Option<u64>,
    pub session_id: Option<String>,
    /// A `compact_boundary` line came: the session was compacted.
    pub compacted: bool,
    /// The `result` line: `Err` with the CLI's text when it is an error.
    pub result: Option<Result<(), String>>,
}

impl CompactScan {
    /// Reads one stdout line. `true` at the `result` line (the run is over).
    pub fn observe(&mut self, v: &Value) -> bool {
        if let Some(sid) = v.get("session_id").and_then(Value::as_str) {
            self.session_id = Some(sid.to_string());
        }
        let kind = v.get("type").and_then(Value::as_str);
        if kind == Some("system")
            && v.get("subtype").and_then(Value::as_str) == Some("compact_boundary")
        {
            self.compacted = true;
            let meta = v.get("compact_metadata");
            let tokens = |k: &str| meta.and_then(|m| m.get(k)).and_then(Value::as_u64);
            self.tokens_before = tokens("pre_tokens");
            self.tokens_after = tokens("post_tokens");
        }
        if kind == Some("result") {
            self.result = Some(
                if v.get("is_error").and_then(Value::as_bool) == Some(true) {
                    Err(result_error_text(v)
                        .unwrap_or_else(|| "Claude Code could not compact.".into()))
                } else {
                    Ok(())
                },
            );
            return true;
        }
        false
    }

    /// The compaction's outcome. `requested` is the resumed session id: a different id in the
    /// output is the session to bind next.
    pub fn outcome(
        self,
        requested: &str,
        exit_code: Option<i32>,
        stderr_tail: &str,
    ) -> Result<crate::CompactionOutcome, crate::ProviderError> {
        match self.result {
            Some(Ok(())) if self.compacted => Ok(crate::CompactionOutcome {
                tokens_before: self.tokens_before,
                tokens_after: self.tokens_after,
                new_session_id: self.session_id.filter(|s| s != requested),
            }),
            Some(Ok(())) => Err(crate::ProviderError::Protocol(
                "Claude Code finished without compacting the session.".into(),
            )),
            Some(Err(e)) => Err(crate::ProviderError::Protocol(e)),
            None => {
                let last = stderr_tail
                    .lines()
                    .rev()
                    .find(|l| !l.trim().is_empty())
                    .map(|l| format!(" {}", l.trim()))
                    .unwrap_or_default();
                let code = exit_code
                    .map(|c| format!(" (exit code {c})"))
                    .unwrap_or_default();
                Err(crate::ProviderError::Unavailable(format!(
                    "Claude Code stopped before compacting{code}.{last}"
                )))
            }
        }
    }
}

/// Reads a child's stderr to the end and keeps its last [`STDERR_TAIL_BYTES`] bytes. Reading it
/// also keeps a chatty CLI from blocking on a full pipe.
pub async fn read_stderr_tail<R: tokio::io::AsyncRead + Unpin>(mut stderr: R) -> String {
    let mut tail: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        match stderr.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                tail.extend_from_slice(&chunk[..n]);
                if tail.len() > STDERR_TAIL_BYTES {
                    let cut = tail.len() - STDERR_TAIL_BYTES;
                    tail.drain(..cut);
                }
            }
        }
    }
    String::from_utf8_lossy(&tail).into_owned()
}

/// A failed Claude run, ready for the timeline: `code` names the cause, `message` is the plain
/// reason shown after "<Provider> couldn't respond:", `detail` holds the exit code and the CLI's
/// own output for "Details".
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeFailure {
    pub code: String,
    pub message: String,
    pub detail: String,
}

/// What a failed run knows about itself.
pub struct FailureInput<'a> {
    pub exit_code: Option<i32>,
    /// Error text of the run's `is_error` result line, if any.
    pub result_error: Option<&'a str>,
    pub stderr_tail: &'a str,
    /// Account folder the CLI used (`CLAUDE_CONFIG_DIR`), `None` for `~/.claude`.
    pub config_dir: Option<&'a Path>,
    pub model: Option<&'a str>,
}

/// Sorts a failed run into a known cause with a plain reason, keeping the exit code and the CLI's
/// text as detail. Unknown causes show the CLI's own last line.
pub fn classify_failure(input: &FailureInput<'_>) -> ClaudeFailure {
    let result_error = input.result_error.map(str::trim).filter(|s| !s.is_empty());
    let stderr_lines: Vec<&str> = input
        .stderr_tail
        .lines()
        .map(str::trim_end)
        .filter(|l| !l.trim().is_empty())
        .collect();
    let haystack = format!(
        "{}\n{}",
        result_error.unwrap_or(""),
        stderr_lines.join("\n")
    )
    .to_lowercase();
    let has = |needles: &[&str]| needles.iter().any(|n| haystack.contains(n));
    let account = display_dir(input.config_dir);

    // No exit code and no error result: the process was killed. An error result whose process
    // was left to exit in the background has no code either, and is classified by its text.
    let (code, message): (String, String) = if input.exit_code.is_none() && result_error.is_none() {
        (
            "killed".into(),
            "Claude Code was stopped before it finished.".into(),
        )
    } else if has(&[
        "not logged in",
        "please run /login",
        "invalid api key",
        "authentication_error",
        "oauth token has expired",
        "no_credential",
        "invalid bearer token",
        "api error: 401",
    ]) {
        let how = match input.config_dir {
            Some(_) => format!("run `CLAUDE_CONFIG_DIR={account} claude /login` in a terminal"),
            None => "run `claude /login` in a terminal".to_string(),
        };
        (
            "auth".into(),
            format!("Not signed in for the account in {account}. To fix it, {how}."),
        )
    } else if has(&[RESUME_NOT_FOUND_TEXT]) {
        (
            "session_missing".into(),
            format!(
                "The thread's previous Claude session is not in {account}. Send again to start a new session."
            ),
        )
    } else if has(&["permission-prompt-tool", "permission prompt tool"]) {
        (
            "permission_tool".into(),
            "This Claude Code version cannot ask for permissions through Fondation (`--permission-prompt-tool stdio`). Update it with `claude update`.".into(),
        )
    } else if let Some(option) = rejected_option(&stderr_lines) {
        (
            "cli_option".into(),
            format!("Claude Code rejected the option `{option}`. Update it with `claude update`."),
        )
    } else if has(&[
        "issue with the selected model",
        "invalid model",
        "model not found",
        "model_not_found",
        "not_found_error",
    ]) {
        let model = input.model.unwrap_or("the selected model");
        (
            "model_not_found".into(),
            format!("The model `{model}` is not available for this account. Pick another model."),
        )
    } else if has(&["overloaded", "api error: 529"]) {
        (
            "overloaded".into(),
            "Anthropic's servers are overloaded. Try again in a minute.".into(),
        )
    } else if has(&[
        "rate limit",
        "rate_limit",
        "too many requests",
        "api error: 429",
        "usage limit",
    ]) {
        (
            "rate_limit".into(),
            "Rate limit reached for this account. Try again later or switch account.".into(),
        )
    } else if has(&[
        "enotfound",
        "econnrefused",
        "econnreset",
        "etimedout",
        "getaddrinfo",
        "fetch failed",
        "network error",
        "connection error",
        "socket hang up",
        "unable to connect",
    ]) {
        (
            "network".into(),
            "Claude Code could not reach Anthropic's servers. Check the network connection.".into(),
        )
    } else {
        let line = result_error
            .and_then(|e| e.lines().map(str::trim).find(|l| !l.is_empty()))
            .or_else(|| stderr_lines.last().map(|l| l.trim()));
        let c = input.exit_code.unwrap_or(-1);
        let message = match line {
            Some(l) => keep_start(l, REASON_MAX_CHARS),
            None => format!("Claude Code exited with code {c} without an error message."),
        };
        (format!("exit_{c}"), message)
    };

    ClaudeFailure {
        code,
        message,
        detail: failure_detail(input, result_error, &stderr_lines, &account),
    }
}

/// "Details" of a failed run: exit code, account folder, model, result error, stderr tail.
fn failure_detail(
    input: &FailureInput<'_>,
    result_error: Option<&str>,
    stderr_lines: &[&str],
    account: &str,
) -> String {
    let mut out = match input.exit_code {
        Some(c) => format!("Exit code: {c}"),
        None => "Exit code: none (stopped by a signal)".to_string(),
    };
    out.push_str(&format!("\nAccount folder: {account}"));
    if let Some(m) = input.model {
        out.push_str(&format!("\nModel: {m}"));
    }
    if let Some(e) = result_error {
        out.push_str(&format!("\nResult error: {e}"));
    }
    if stderr_lines.is_empty() {
        out.push_str("\nstderr: (empty)");
    } else {
        let tail = &stderr_lines[stderr_lines.len().saturating_sub(DETAIL_MAX_LINES)..];
        out.push_str("\nstderr (last lines):\n");
        out.push_str(&tail.join("\n"));
    }
    keep_end(&out, DETAIL_MAX_CHARS)
}

/// The option a CLI refused, read from its stderr tail (see [`rejected_option`]).
pub(crate) fn refused_option(stderr_tail: &str) -> Option<String> {
    let lines: Vec<&str> = stderr_tail
        .lines()
        .map(str::trim_end)
        .filter(|l| !l.trim().is_empty())
        .collect();
    rejected_option(&lines)
}

/// The option a CLI refused ("unknown option '--x'", "option '--x <v>' argument 'y' is
/// invalid"), as written on the command line.
fn rejected_option(stderr_lines: &[&str]) -> Option<String> {
    for line in stderr_lines.iter().rev() {
        let l = line.trim();
        // ASCII lowering keeps byte offsets equal to `l`'s (`to_lowercase` can change lengths).
        let lower = l.to_ascii_lowercase();
        let quoted = |s: &str| -> Option<String> {
            let rest = s.split_once('\'')?.1;
            let name = rest.split_once('\'')?.0;
            Some(name.split_whitespace().next().unwrap_or(name).to_string())
        };
        if let Some(i) = lower.find("unknown option") {
            return quoted(&l[i..]).or_else(|| Some(l.to_string()));
        }
        if lower.contains("option '") && lower.contains("is invalid") {
            let opt = quoted(&l[lower.find("option '")?..])?;
            let value = l
                .split("argument '")
                .nth(1)
                .and_then(|r| r.split('\'').next())
                .unwrap_or("");
            return Some(if value.is_empty() {
                opt
            } else {
                format!("{opt} {value}")
            });
        }
    }
    None
}

/// `~/` form of an account folder, `~/.claude` when none is set.
fn display_dir(dir: Option<&Path>) -> String {
    let Some(d) = dir else {
        return "~/.claude".to_string();
    };
    if let Some(home) = fondation_platform::paths::home_dir()
        && let Ok(rest) = d.strip_prefix(home)
    {
        return format!("~/{}", rest.display());
    }
    d.display().to_string()
}

fn keep_start(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_string();
    }
    format!("{}…", s.chars().take(max).collect::<String>())
}

fn keep_end(s: &str, max: usize) -> String {
    let n = s.chars().count();
    if n <= max {
        return s.to_string();
    }
    format!("…{}", s.chars().skip(n - max).collect::<String>())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    struct Tmp(PathBuf);
    impl Tmp {
        fn new() -> Self {
            let p = std::env::temp_dir().join(format!(
                "fu-claude-session-{}",
                uuid::Uuid::now_v7().simple()
            ));
            std::fs::create_dir_all(&p).unwrap();
            Self(p)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for Tmp {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn usage_limit_reset_is_read_only_when_the_text_names_it() {
        let now = 1_800_000_000_000;
        assert_eq!(
            usage_limit_reset_ms("Claude AI usage limit reached|1800003600", now),
            Some(1_800_003_600_000)
        );
        assert_eq!(
            usage_limit_reset_ms("Usage limit reached. Try later.", now),
            None
        );
        // A time already past is no reset time.
        assert_eq!(usage_limit_reset_ms("limit|1700000000", now), None);
        let ev = json!({"type": "rate_limit_event",
            "rate_limit_info": {"status": "rejected", "resetsAt": 1_800_007_200}});
        assert_eq!(rate_limit_event_reset_ms(&ev, now), Some(1_800_007_200_000));
        let ok = json!({"type": "rate_limit_event",
            "rate_limit_info": {"status": "allowed", "resetsAt": 1_800_007_200}});
        assert_eq!(rate_limit_event_reset_ms(&ok, now), None);
    }

    #[test]
    fn compact_scan_reads_the_boundary_and_the_new_session() {
        let mut scan = CompactScan::default();
        assert!(!scan.observe(&json!({"type": "system", "subtype": "init", "session_id": "s1"})));
        assert!(
            !scan.observe(&json!({"type": "system", "subtype": "compact_boundary",
            "session_id": "s2", "compact_metadata": {"trigger": "manual", "pre_tokens": 120000}}))
        );
        assert!(scan.observe(&json!({"type": "result", "is_error": false, "session_id": "s2"})));
        let out = scan.outcome("s1", Some(0), "").unwrap();
        assert_eq!(out.tokens_before, Some(120_000));
        assert_eq!(out.tokens_after, None);
        assert_eq!(out.new_session_id.as_deref(), Some("s2"));

        let mut failed = CompactScan::default();
        failed.observe(
            &json!({"type": "result", "is_error": true, "result": "No conversation found"}),
        );
        assert!(failed.outcome("s1", Some(1), "").is_err());
        assert!(
            CompactScan::default()
                .outcome("s1", Some(1), "boom\n")
                .is_err()
        );
    }

    #[test]
    fn rejected_option_survives_non_ascii_stderr() {
        // `İ` lowercases to 3 bytes: byte offsets of `to_lowercase` would not match the line.
        let lines = ["İİİİ error: unknown option '--fast'"];
        assert_eq!(rejected_option(&lines).as_deref(), Some("--fast"));
    }

    #[test]
    fn error_result_without_exit_code_is_classified_by_its_text() {
        let f = classify_failure(&FailureInput {
            exit_code: None,
            result_error: Some("API Error: 529 overloaded"),
            stderr_tail: "",
            config_dir: None,
            model: None,
        });
        assert_eq!(f.code, "overloaded");
    }

    #[test]
    fn transcript_lookup_scans_every_project_folder() {
        let root = Tmp::new();
        let proj = root.path().join("projects").join("-Users-me-repo");
        std::fs::create_dir_all(&proj).unwrap();
        std::fs::write(proj.join("abc-123.jsonl"), "{}\n").unwrap();
        assert_eq!(
            session_transcript_exists(root.path(), "abc-123"),
            Some(true)
        );
        assert_eq!(
            session_transcript_exists(root.path(), "zzz-999"),
            Some(false)
        );
        // Unknown when there is no projects folder, or for an id that is not a plain name.
        let empty = Tmp::new();
        assert_eq!(session_transcript_exists(empty.path(), "abc-123"), None);
        assert_eq!(session_transcript_exists(root.path(), "../x"), None);
    }

    #[test]
    fn config_root_prefers_turn_env_then_instance_folder() {
        let env = vec![("CLAUDE_CONFIG_DIR".to_string(), "/tmp/acct".to_string())];
        assert_eq!(
            claude_config_root(&env, Some(Path::new("/tmp/other"))),
            Some(PathBuf::from("/tmp/acct"))
        );
        assert_eq!(
            claude_config_root(&[], Some(Path::new("/tmp/other"))),
            Some(PathBuf::from("/tmp/other"))
        );
    }

    #[test]
    fn resume_not_found_is_read_from_the_result_line() {
        let r = json!({"type":"result","is_error":true,"errors":["No conversation found with session ID: x"],"startup_failure_reason":"resume_target_not_found"});
        assert!(is_resume_not_found(&r));
        let r = json!({"type":"result","is_error":true,"errors":["No conversation found with session ID: x"]});
        assert!(is_resume_not_found(&r));
        let r = json!({"type":"result","is_error":true,"result":"API Error: 529 overloaded"});
        assert!(!is_resume_not_found(&r));
        assert_eq!(
            result_error_text(&r).as_deref(),
            Some("API Error: 529 overloaded")
        );
    }

    fn classify(
        exit: Option<i32>,
        result_error: Option<&str>,
        stderr: &str,
        dir: Option<&Path>,
    ) -> ClaudeFailure {
        classify_failure(&FailureInput {
            exit_code: exit,
            result_error,
            stderr_tail: stderr,
            config_dir: dir,
            model: Some("claude-opus-5-5"),
        })
    }

    #[test]
    fn not_signed_in_names_the_account_folder() {
        let f = classify(
            Some(1),
            Some("Not logged in · Please run /login"),
            "",
            Some(Path::new("/tmp/acct-work")),
        );
        assert_eq!(f.code, "auth");
        assert!(f.message.contains("/tmp/acct-work"), "{}", f.message);
        assert!(
            f.message
                .contains("CLAUDE_CONFIG_DIR=/tmp/acct-work claude /login"),
            "{}",
            f.message
        );
        assert!(f.detail.starts_with("Exit code: 1\n"), "{}", f.detail);
        assert!(f.detail.contains("Not logged in"), "{}", f.detail);
        let f = classify(
            Some(1),
            None,
            "Invalid API key · Fix external API key\n",
            None,
        );
        assert_eq!(f.code, "auth");
        assert!(f.message.contains("run `claude /login`"), "{}", f.message);
    }

    #[test]
    fn known_causes_are_sorted() {
        let cases: [(Option<&str>, &str, &str); 8] = [
            (Some("API Error: 429 rate_limit_error"), "", "rate_limit"),
            (Some("API Error: 529 overloaded_error"), "", "overloaded"),
            (None, "error: unknown option '--effort'\n", "cli_option"),
            (
                Some("There's an issue with the selected model (claude-x). It may not exist."),
                "",
                "model_not_found",
            ),
            (
                None,
                "Error: --permission-prompt-tool stdio requires --input-format stream-json",
                "permission_tool",
            ),
            (
                None,
                "Error: getaddrinfo ENOTFOUND api.anthropic.com",
                "network",
            ),
            (
                Some("No conversation found with session ID: abc"),
                "",
                "session_missing",
            ),
            (None, "something odd happened\n", "exit_1"),
        ];
        for (result, stderr, code) in cases {
            let f = classify(Some(1), result, stderr, None);
            assert_eq!(f.code, code, "{result:?} {stderr:?} -> {f:?}");
            assert!(!f.message.contains("non-zero"), "{f:?}");
        }
    }

    #[test]
    fn rejected_option_keeps_the_flag_and_value() {
        let f = classify(
            Some(1),
            None,
            "error: option '--permission-mode <mode>' argument 'bogus' is invalid. Allowed choices are acceptEdits, auto.\n",
            None,
        );
        assert_eq!(f.code, "cli_option");
        assert!(
            f.message.contains("`--permission-mode bogus`"),
            "{}",
            f.message
        );
        let f = classify(Some(2), None, "error: unknown option '--foo'\n", None);
        assert!(f.message.contains("`--foo`"), "{}", f.message);
        assert!(f.detail.contains("Exit code: 2"), "{}", f.detail);
    }

    #[test]
    fn unknown_cause_shows_the_cli_line_and_keeps_the_tail() {
        let f = classify(Some(1), None, "noise\nboom: it broke\n", None);
        assert_eq!(f.code, "exit_1");
        assert_eq!(f.message, "boom: it broke");
        assert!(f.detail.contains("noise\nboom: it broke"), "{}", f.detail);
        let f = classify(Some(3), None, "  \n", None);
        assert_eq!(
            f.message,
            "Claude Code exited with code 3 without an error message."
        );
        assert!(f.detail.contains("stderr: (empty)"));
        let f = classify(None, None, "", None);
        assert_eq!(f.code, "killed");
        let long = "x".repeat(9000);
        let f = classify(Some(1), None, &long, None);
        assert!(f.message.chars().count() <= REASON_MAX_CHARS + 1);
        assert!(f.detail.chars().count() <= DETAIL_MAX_CHARS + 1);
    }
}
