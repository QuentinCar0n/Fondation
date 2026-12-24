//! Test configuration of the E2E user bench for the Usage limits (scenario US3, 2026-12-21).
//!
//! The bench starts its throwaway daemon with `FONDATION_ENABLE_REPLAY=1` and
//! `FONDATION_REPLAY_ONLY=1`: scripted agents only. Under it `GET /api/usage/limits` reads no
//! account of the Mac it runs on. Before, every bench Usage page or sidebar gauge sent the owner's
//! real OAuth tokens to Anthropic and ran `codex app-server` and `agy usage` on their sign-ins.

/// True under the bench's test configuration: the limits endpoint returns no account card.
pub fn accounts_off() -> bool {
    ["FONDATION_ENABLE_REPLAY", "FONDATION_REPLAY_ONLY"]
        .iter()
        .all(|k| std::env::var(k).is_ok_and(|v| v == "1"))
}

/// Set to `none`: the Claude sign-in of this Mac is not read, neither in the login Keychain nor in
/// `.credentials.json`. `.cargo/config.toml` sets it for the tests and the daemons they start.
const CLAUDE_SIGN_IN_ENV: &str = "FONDATION_CLAUDE_SIGN_IN";

/// True in a unit test, and where [`CLAUDE_SIGN_IN_ENV`] is `none`.
pub fn claude_sign_in_off() -> bool {
    cfg!(test) || std::env::var(CLAUDE_SIGN_IN_ENV).is_ok_and(|v| v == "none")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The token belongs to the user: a test never reads it, even where one is there to read.
    #[tokio::test]
    async fn a_test_reads_no_claude_sign_in() {
        use crate::usage_limits::{ClaudeTarget, read_claude_credentials};
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join(".claude");
        std::fs::create_dir_all(&dir).unwrap();
        let fake = r#"{"claudeAiOauth":{"accessToken":"fake-token"}}"#;
        std::fs::write(dir.join(".credentials.json"), fake).unwrap();
        let target = ClaudeTarget {
            key: "claude-default".into(),
            label: "Claude".into(),
            config_dir: None,
        };
        let read = read_claude_credentials(home.path(), &target).await;
        assert!(read.is_none());
        // The other tests and the daemons they start.
        assert_eq!(
            std::env::var(CLAUDE_SIGN_IN_ENV).as_deref(),
            Ok("none"),
            "set in .cargo/config.toml"
        );
    }

    #[test]
    fn replay_only_configuration_reads_no_account() {
        // Only this test sets these variables in this test binary.
        unsafe { std::env::remove_var("FONDATION_REPLAY_ONLY") };
        unsafe { std::env::set_var("FONDATION_ENABLE_REPLAY", "1") };
        assert!(!accounts_off(), "replay alone keeps the accounts");
        unsafe { std::env::set_var("FONDATION_REPLAY_ONLY", "1") };
        assert!(accounts_off());
        unsafe {
            std::env::remove_var("FONDATION_REPLAY_ONLY");
            std::env::remove_var("FONDATION_ENABLE_REPLAY");
        }
        assert!(!accounts_off());
    }
}
