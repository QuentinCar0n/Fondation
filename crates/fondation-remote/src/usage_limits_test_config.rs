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

#[cfg(test)]
mod tests {
    use super::*;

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
