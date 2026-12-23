//! Blocks of a text that only grows (`MarkdownIncrementalParse`): the blocks before the last line
//! where nothing was open are kept, each new text parses only the lines after them.

use super::parser::{Block, BlockParser};

#[derive(Debug, Default)]
pub(crate) struct IncrementalParse {
    pub source: String,
    pub blocks: Vec<Block>,
    /// The first `frozen` blocks are those of the first `frozen_bytes` bytes, which end at a line
    /// start.
    frozen: usize,
    pub frozen_bytes: usize,
    /// Leading blocks that a longer text keeps as they are.
    pub stable: usize,
    /// First block that the last update changed.
    pub changed_from: usize,
    /// Lines read by the last update.
    pub last_parsed_lines: usize,
    parsed: bool,
}

impl IncrementalParse {
    /// Whether `text` begins with the frozen part of the last text.
    pub fn extends(&self, text: &str) -> bool {
        let n = self.frozen_bytes;
        n > 0 && text.as_bytes().get(..n) == Some(&self.source.as_bytes()[..n])
    }

    /// Reads the whole text again, but parses only what follows the frozen blocks.
    pub fn update(&mut self, text: &str) {
        if self.parsed && text == self.source {
            self.changed_from = self.blocks.len();
            return;
        }
        if !self.extends(text) {
            self.frozen = 0;
            self.frozen_bytes = 0;
        }
        text.clone_into(&mut self.source);
        self.parse_tail();
    }

    /// The text grew by `delta`.
    pub fn append(&mut self, delta: &str) {
        if self.parsed && delta.is_empty() {
            self.changed_from = self.blocks.len();
            return;
        }
        self.source.push_str(delta);
        self.parse_tail();
    }

    fn parse_tail(&mut self) {
        self.parsed = true;
        let mut parser = BlockParser::default();
        let mut clean = None;
        let mut offset = 0;
        let mut emitted = 0;
        let mut lines = 0;
        let tail = &self.source[self.frozen_bytes..];
        for line in tail.split_inclusive('\n').chain(
            // `split` gives an empty last line after a final line end, `split_inclusive` does not.
            (tail.is_empty() || tail.ends_with('\n')).then_some(""),
        ) {
            // The state at a line start no longer changes as the text grows.
            if lines > 0 && parser.is_clean() {
                clean = Some((offset, parser.blocks.len()));
            }
            // The last line can still grow: what it emits is not complete.
            emitted = parser.blocks.len();
            parser.feed(line.strip_suffix('\n').unwrap_or(line));
            lines += 1;
            offset += line.len();
        }
        let old = self.blocks.split_off(self.frozen);
        let mut new = parser.finish();
        let same = new.iter().zip(&old).take_while(|(n, o)| n == o).count();
        self.changed_from = self.frozen + same;
        self.stable = self.frozen + emitted;
        self.blocks.append(&mut new);
        if let Some((bytes, blocks)) = clean {
            self.frozen += blocks;
            self.frozen_bytes += bytes;
        }
        self.last_parsed_lines = lines;
    }
}
