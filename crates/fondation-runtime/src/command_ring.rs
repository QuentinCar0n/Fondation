//! Bounded store behind `CommandOutputHub`: one byte ring per command, and a cap on how many
//! commands and how many bytes are held in total. The daemon lives for weeks under launchd, so
//! a ring per command that is never removed is a leak.
//!
//! Eviction removes whole commands, never part of one. Candidates, in order:
//! 1. commands that are finished, or that have been silent for `RUNNING_GRACE_MS` (a turn that
//!    was interrupted never reports an exit code), least recently used first;
//! 2. commands still producing output, least recently used first.
//!
//! The command being written to is never evicted by its own write.

use std::collections::{HashMap, VecDeque};

/// Bytes held for one command.
pub const COMMAND_RING_MAX_BYTES: usize = 1024 * 1024;
/// Commands whose output is held at once.
pub const COMMAND_HUB_MAX_ENTRIES: usize = 256;
/// Bytes held across every command.
pub const COMMAND_HUB_MAX_TOTAL_BYTES: usize = 64 * 1024 * 1024;
/// A command with no exit code that produced nothing for this long is evicted like a finished
/// one.
pub(crate) const RUNNING_GRACE_MS: i64 = 10 * 60 * 1000;

#[derive(Clone, Copy)]
pub(crate) struct RingLimits {
    pub per_command_bytes: usize,
    pub max_entries: usize,
    pub max_total_bytes: usize,
}

impl Default for RingLimits {
    fn default() -> Self {
        Self {
            per_command_bytes: COMMAND_RING_MAX_BYTES,
            max_entries: COMMAND_HUB_MAX_ENTRIES,
            max_total_bytes: COMMAND_HUB_MAX_TOTAL_BYTES,
        }
    }
}

struct Ring {
    buf: VecDeque<u8>,
    finished: bool,
    last_push_ms: i64,
    /// Order of the last write or read (higher is more recent).
    last_use: u64,
}

#[derive(Default)]
pub(crate) struct CommandRings {
    rings: HashMap<String, Ring>,
    total_bytes: usize,
    clock: u64,
    limits: RingLimits,
}

impl CommandRings {
    #[cfg(test)]
    pub(crate) fn with_limits(limits: RingLimits) -> Self {
        Self {
            limits,
            ..Self::default()
        }
    }

    fn tick(&mut self) -> u64 {
        self.clock += 1;
        self.clock
    }

    /// Appends `chunk` to the command's ring and returns the ring length afterwards.
    pub(crate) fn push(&mut self, command_id: &str, chunk: &[u8], now_ms: i64) -> usize {
        let cap = self.limits.per_command_bytes;
        let last_use = self.tick();
        let ring = self
            .rings
            .entry(command_id.to_string())
            .or_insert_with(|| Ring {
                buf: VecDeque::new(),
                finished: false,
                last_push_ms: now_ms,
                last_use,
            });
        ring.last_push_ms = now_ms;
        ring.last_use = last_use;
        let before = ring.buf.len();
        if chunk.len() >= cap {
            ring.buf.clear();
            ring.buf.extend(&chunk[chunk.len() - cap..]);
        } else {
            let over = (before + chunk.len()).saturating_sub(cap);
            ring.buf.drain(..over);
            ring.buf.extend(chunk);
        }
        let after = ring.buf.len();
        self.total_bytes = self.total_bytes - before + after;
        self.evict(command_id, now_ms);
        after
    }

    /// The command reported an exit code: its output becomes a first eviction candidate. The
    /// exit code can arrive before the output does, so an unknown command is remembered too.
    pub(crate) fn mark_finished(&mut self, command_id: &str, now_ms: i64) {
        let last_use = self.tick();
        self.rings
            .entry(command_id.to_string())
            .or_insert_with(|| Ring {
                buf: VecDeque::new(),
                finished: true,
                last_push_ms: now_ms,
                last_use,
            })
            .finished = true;
        self.evict(command_id, now_ms);
    }

    /// Whether any output of this command is held.
    pub(crate) fn contains(&self, command_id: &str) -> bool {
        self.rings
            .get(command_id)
            .is_some_and(|r| !r.buf.is_empty())
    }

    /// Copy of the held output. Reading counts as a use.
    pub(crate) fn snapshot(&mut self, command_id: &str) -> Vec<u8> {
        let last_use = self.tick();
        match self.rings.get_mut(command_id) {
            Some(ring) => {
                ring.last_use = last_use;
                ring.buf.iter().copied().collect()
            }
            None => Vec::new(),
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.rings.len()
    }

    #[cfg(test)]
    pub(crate) fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    fn evict(&mut self, keep: &str, now_ms: i64) {
        while self.rings.len() > self.limits.max_entries
            || self.total_bytes > self.limits.max_total_bytes
        {
            let victim = self
                .rings
                .iter()
                .filter(|(id, _)| id.as_str() != keep)
                .min_by_key(|(_, r)| {
                    let live = !r.finished && now_ms - r.last_push_ms < RUNNING_GRACE_MS;
                    (live, r.last_use)
                })
                .map(|(id, _)| id.clone());
            let Some(victim) = victim else { break };
            if let Some(ring) = self.rings.remove(&victim) {
                self.total_bytes -= ring.buf.len();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rings(per_command_bytes: usize, max_entries: usize, max_total_bytes: usize) -> CommandRings {
        CommandRings::with_limits(RingLimits {
            per_command_bytes,
            max_entries,
            max_total_bytes,
        })
    }

    #[test]
    fn a_ring_keeps_only_its_tail() {
        let mut r = rings(8, 10, 1000);
        assert_eq!(r.push("a", b"12345", 0), 5);
        assert_eq!(r.push("a", b"6789", 0), 8);
        assert_eq!(r.snapshot("a"), b"23456789");
        // One chunk larger than the ring.
        assert_eq!(r.push("a", b"abcdefghijkl", 0), 8);
        assert_eq!(r.snapshot("a"), b"efghijkl");
        assert_eq!(r.total_bytes(), 8);
    }

    #[test]
    fn entry_count_is_bounded_and_the_least_recently_used_goes_first() {
        let mut r = rings(100, 3, 10_000);
        r.push("a", b"a", 0);
        r.push("b", b"b", 0);
        r.push("c", b"c", 0);
        // Reading "a" makes "b" the least recently used.
        assert_eq!(r.snapshot("a"), b"a");
        r.push("d", b"d", 0);
        assert_eq!(r.len(), 3);
        assert!(r.contains("a") && !r.contains("b") && r.contains("c") && r.contains("d"));
        assert_eq!(r.total_bytes(), 3);
    }

    #[test]
    fn finished_commands_are_evicted_before_running_ones() {
        let mut r = rings(100, 3, 10_000);
        r.push("old_running", b"x", 0);
        r.push("done", b"x", 0);
        r.push("running", b"x", 0);
        r.mark_finished("done", 0);
        // "done" was used last, yet it goes first: the two others still run.
        r.push("new", b"x", 1);
        assert!(!r.contains("done"));
        assert!(r.contains("old_running") && r.contains("running") && r.contains("new"));
        // Nothing finished is left: the least recently used running command goes.
        r.push("newer", b"x", 2);
        assert!(!r.contains("old_running"));
        assert!(r.contains("running") && r.contains("new") && r.contains("newer"));
    }

    #[test]
    fn a_running_command_keeps_its_output_for_replay_under_pressure() {
        let mut r = rings(100, 4, 10_000);
        r.push("build", b"step 1\n", 0);
        for i in 0..50 {
            let id = format!("cmd_{i}");
            r.push(&id, b"out", i);
            r.mark_finished(&id, i);
            r.push("build", b".", i);
        }
        assert_eq!(r.len(), 4);
        assert!(r.snapshot("build").starts_with(b"step 1\n"));
    }

    #[test]
    fn a_silent_command_without_exit_code_stops_being_protected() {
        let mut r = rings(100, 2, 10_000);
        r.push("interrupted", b"x", 0);
        r.push("done", b"x", RUNNING_GRACE_MS);
        r.mark_finished("done", RUNNING_GRACE_MS);
        // "interrupted" has been silent for the whole grace: plain LRU order applies.
        r.push("new", b"x", RUNNING_GRACE_MS);
        assert!(!r.contains("interrupted"));
        assert!(r.contains("done") && r.contains("new"));
    }

    #[test]
    fn total_bytes_are_bounded() {
        let mut r = rings(10, 100, 25);
        r.push("a", b"0123456789", 0);
        r.push("b", b"0123456789", 0);
        r.push("c", b"0123456789", 0);
        assert_eq!(r.total_bytes(), 20);
        assert!(!r.contains("a") && r.contains("b") && r.contains("c"));
        // The command being written is never evicted by its own write.
        let mut one = rings(10, 100, 4);
        assert_eq!(one.push("big", b"0123456789", 0), 10);
        assert!(one.contains("big"));
    }

    #[test]
    fn exit_code_before_output_is_remembered() {
        let mut r = rings(100, 2, 10_000);
        r.mark_finished("early", 0);
        assert!(!r.contains("early"));
        r.push("early", b"late output", 0);
        r.push("running", b"x", 0);
        r.push("other", b"x", 0);
        assert!(!r.contains("early"));
        assert!(r.contains("running") && r.contains("other"));
    }

    #[test]
    fn default_limits_are_the_named_constants() {
        let l = RingLimits::default();
        assert_eq!(l.max_entries, COMMAND_HUB_MAX_ENTRIES);
        assert_eq!(l.max_total_bytes, COMMAND_HUB_MAX_TOTAL_BYTES);
        assert_eq!(l.per_command_bytes, COMMAND_RING_MAX_BYTES);
    }
}
