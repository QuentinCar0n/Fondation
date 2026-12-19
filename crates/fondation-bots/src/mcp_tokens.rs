//! Bearer tokens of `POST /mcp/computer/{thread_id}` (SPEC section 12): one random token per bot
//! home thread, created on first use, kept in memory only and handed to that thread's sessions.
//! A token opens its own thread's route and no other.

use std::collections::HashMap;

use parking_lot::Mutex;
use rand::RngCore;

#[derive(Default)]
pub struct McpTokens {
    tokens: Mutex<HashMap<String, String>>,
}

impl McpTokens {
    pub fn new() -> Self {
        Self::default()
    }

    /// The thread's token (64 hex characters), created the first time.
    pub fn token_for(&self, thread_id: &str) -> String {
        self.tokens
            .lock()
            .entry(thread_id.to_string())
            .or_insert_with(|| {
                let mut bytes = [0u8; 32];
                rand::thread_rng().fill_bytes(&mut bytes);
                bytes.iter().map(|b| format!("{b:02x}")).collect()
            })
            .clone()
    }

    /// True only for the token issued to this thread (constant-time compare).
    pub fn verify(&self, thread_id: &str, presented: &str) -> bool {
        let tokens = self.tokens.lock();
        let Some(expected) = tokens.get(thread_id) else {
            return false;
        };
        let (a, b) = (expected.as_bytes(), presented.as_bytes());
        !a.is_empty()
            && a.len() == b.len()
            && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
    }

    /// Gives a thread a known token (tests only).
    #[cfg(test)]
    pub(crate) fn preset(&self, thread_id: &str, token: &str) {
        self.tokens
            .lock()
            .insert(thread_id.to_string(), token.to_string());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_is_per_thread_and_stable() {
        let t = McpTokens::new();
        let a = t.token_for("thread_a");
        assert_eq!(a.len(), 64);
        assert_eq!(t.token_for("thread_a"), a);
        let b = t.token_for("thread_b");
        assert_ne!(a, b);
        assert!(t.verify("thread_a", &a));
        assert!(!t.verify("thread_a", &b));
        assert!(!t.verify("thread_b", &a));
    }

    #[test]
    fn unknown_thread_or_empty_token_is_refused() {
        let t = McpTokens::new();
        assert!(!t.verify("thread_x", ""));
        assert!(!t.verify("thread_x", "anything"));
        let a = t.token_for("thread_a");
        assert!(!t.verify("thread_a", ""));
        assert!(!t.verify("thread_a", &a[..63]));
    }
}
