//! Live output of the commands (`CommandOutputBuffer.swift`). The daemon pushes the output of every
//! command of every thread, in chunks. Each command keeps the end of its output, the most recent
//! commands only, and what arrived is published together.

use std::collections::{BTreeSet, HashMap};
use std::sync::{Mutex, PoisonError};

/// Kept per command.
const MAX_BYTES: usize = 256 * 1024;
/// Commands kept, the least recently written leaves first.
const MAX_COMMANDS: usize = 128;

struct Output {
    text: String,
    /// The start of a character whose end is in the next chunk, 3 bytes at most.
    partial: Vec<u8>,
    /// When it was last written.
    used: u64,
}

struct State {
    max_bytes: usize,
    max_commands: usize,
    outputs: HashMap<String, Output>,
    changed: BTreeSet<String>,
    clock: u64,
}

/// The output of the commands that run. Call `flush` ten times a second at most.
#[derive(uniffi::Object)]
pub struct CommandOutputs(Mutex<State>);

impl Default for CommandOutputs {
    fn default() -> Self {
        Self::with_limits(MAX_BYTES, MAX_COMMANDS)
    }
}

#[uniffi::export]
impl CommandOutputs {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// The payload of a `command_output_chunk`. False: it is not one.
    pub fn append_chunk(&self, payload_json: String) -> bool {
        #[derive(serde::Deserialize)]
        struct Chunk {
            command_id: String,
            data: Vec<u8>,
        }
        let Ok(chunk) = serde_json::from_str::<Chunk>(&payload_json) else {
            return false;
        };
        self.append(&chunk.command_id, &chunk.data);
        true
    }

    /// The whole output, asked of the daemon (`GET /api/command-output/<id>`).
    pub fn set(&self, command_id: String, text: String) {
        self.with(|s| {
            let max = s.max_bytes;
            let o = s.output(&command_id);
            o.partial.clear();
            o.text = tail(&text, max).into();
        });
    }

    /// The command ended: a character that was cut will not get its end.
    pub fn finish(&self, command_id: String) {
        self.with(|s| {
            let max = s.max_bytes;
            let Some(o) = s.outputs.get_mut(&command_id) else {
                return;
            };
            let rest = std::mem::take(&mut o.partial);
            if !rest.is_empty() {
                o.push(&rest, max);
                s.changed.insert(command_id);
            }
        });
    }

    /// The commands whose output changed since the last call.
    pub fn flush(&self) -> Vec<String> {
        self.with(|s| {
            while s.outputs.len() > s.max_commands {
                let oldest = s.outputs.iter().min_by_key(|(_, o)| o.used);
                let Some(id) = oldest.map(|(id, _)| id.clone()) else {
                    break;
                };
                s.outputs.remove(&id);
                s.changed.insert(id);
            }
            std::mem::take(&mut s.changed).into_iter().collect()
        })
    }

    pub fn text(&self, command_id: String) -> Option<String> {
        self.with(|s| {
            let max = s.max_bytes;
            s.outputs
                .get(&command_id)
                .map(|o| tail(&o.text, max).to_string())
        })
    }

    /// The app moved to another daemon.
    pub fn clear(&self) {
        self.with(|s| {
            s.outputs.clear();
            s.changed.clear();
        });
    }
}

impl CommandOutputs {
    fn with_limits(max_bytes: usize, max_commands: usize) -> Self {
        Self(Mutex::new(State {
            max_bytes,
            max_commands,
            outputs: HashMap::new(),
            changed: BTreeSet::new(),
            clock: 0,
        }))
    }

    fn with<T>(&self, f: impl FnOnce(&mut State) -> T) -> T {
        f(&mut self.0.lock().unwrap_or_else(PoisonError::into_inner))
    }

    fn append(&self, command_id: &str, bytes: &[u8]) {
        self.with(|s| {
            let max = s.max_bytes;
            let o = s.output(command_id);
            let mut all = std::mem::take(&mut o.partial);
            all.extend_from_slice(bytes);
            let complete = all.len() - unfinished(&all);
            o.partial = all.split_off(complete);
            o.push(&all, max);
        });
    }
}

impl State {
    fn output(&mut self, id: &str) -> &mut Output {
        self.clock += 1;
        self.changed.insert(id.into());
        let o = self.outputs.entry(id.into()).or_insert_with(|| Output {
            text: String::new(),
            partial: Vec::new(),
            used: 0,
        });
        o.used = self.clock;
        o
    }
}

impl Output {
    /// Trimmed past twice the limit only: an append stays cheap.
    fn push(&mut self, bytes: &[u8], max: usize) {
        self.text.push_str(&String::from_utf8_lossy(bytes));
        if self.text.len() > 2 * max {
            self.text = tail(&self.text, max).into();
        }
    }
}

/// Bytes at the end that start a character without its end, 0 to 3.
fn unfinished(bytes: &[u8]) -> usize {
    for (back, byte) in bytes.iter().rev().take(4).enumerate() {
        let needed = match byte {
            0x80..=0xBF => continue,
            0xF0.. => 4,
            0xE0.. => 3,
            0xC0.. => 2,
            _ => 1,
        };
        return if back + 1 < needed { back + 1 } else { 0 };
    }
    0
}

/// The last `max` bytes at most, from the start of a line when one is close, never inside a
/// character.
fn tail(text: &str, max: usize) -> &str {
    if text.len() <= max {
        return text;
    }
    let bytes = text.as_bytes();
    let mut start = text.len() - max;
    if bytes[start - 1] != b'\n' {
        let near = &bytes[start..start + (max / 4).max(1)];
        match near.iter().position(|b| *b == b'\n') {
            Some(at) if start + at + 1 < text.len() => start += at + 1,
            _ => {
                while !text.is_char_boundary(start) {
                    start += 1;
                }
            }
        }
    }
    &text[start..]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(o: &CommandOutputs, id: &str) -> String {
        o.text(id.into()).unwrap_or_default()
    }

    #[test]
    fn a_character_cut_between_two_chunks_is_whole() {
        let o = CommandOutputs::new();
        let bytes = "é🙂".as_bytes();
        for b in bytes {
            o.append("a", &[*b]);
        }
        assert_eq!(text(&o, "a"), "é🙂");
        assert_eq!(o.flush(), ["a"]);
        assert!(o.flush().is_empty());
        // The end never comes.
        o.append("a", &bytes[..1]);
        assert_eq!(text(&o, "a"), "é🙂");
        o.finish("a".into());
        assert_eq!(text(&o, "a"), "é🙂\u{FFFD}");
        o.append("b", &[b'x', 0xFF, b'y']);
        assert_eq!(text(&o, "b"), "x\u{FFFD}y");
    }

    #[test]
    fn only_the_end_stays_from_the_start_of_a_line() {
        let o = CommandOutputs::with_limits(12, 8);
        o.append("a", b"first line\nsecond\nthird\n");
        assert_eq!(text(&o, "a"), "econd\nthird\n");
        o.set("a".into(), "first line\n\nsecond\nthird\n".into());
        assert_eq!(text(&o, "a"), "econd\nthird\n");
        o.set("a".into(), "one\ntwo\nthree\nfour\n".into());
        assert_eq!(text(&o, "a"), "three\nfour\n");
        o.set("a".into(), "0123456789abcdefgh".into());
        assert_eq!(text(&o, "a"), "6789abcdefgh");
        o.set("a".into(), "ééééééééé".into());
        assert_eq!(text(&o, "a"), "éééééé");
        o.append("a", "x".repeat(40).as_bytes());
        assert_eq!(text(&o, "a").len(), 12);
    }

    #[test]
    fn the_oldest_commands_leave() {
        let o = CommandOutputs::with_limits(100, 2);
        for id in ["a", "b", "a", "c"] {
            o.append(id, b"1");
        }
        assert_eq!(o.flush(), ["a", "b", "c"]);
        assert_eq!((text(&o, "a"), o.text("b".into())), ("11".into(), None));
        o.clear();
        assert_eq!(o.text("a".into()), None);
    }

    #[test]
    fn chunks_of_the_stream() {
        let o = CommandOutputs::new();
        assert!(o.append_chunk(r#"{"command_id":"c","seq":1,"data":[104,105]}"#.into()));
        assert!(!o.append_chunk(r#"{"data":"hi"}"#.into()));
        assert_eq!(text(&o, "c"), "hi");
    }
}
