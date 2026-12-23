//! Line by line block parser (`MarkdownBlockParser`). Not CommonMark: a numbered list restarts at 1,
//! there is no rule line, no setext title, no indented code, and `#word` is a title.

use super::table::{TableAlign, is_separator, table_cells};
use super::template::{MarkdownTemplate, parse_directive};
use crate::logic::swift::split_line_feed;
use crate::logic::swift_text::{
    count, has_prefix, has_suffix, is_number, is_space, leading_run, trim,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ListItem {
    pub text: String,
    /// None: not a checkbox.
    pub checked: Option<bool>,
    pub nested: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct NumberedItem {
    pub text: String,
    pub n: u32,
    pub nested: bool,
    /// A `-` under a numbered item: shown with a bullet, no number.
    pub bullet: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Block {
    Paragraph(String),
    Bullet(Vec<ListItem>),
    Numbered(Vec<NumberedItem>),
    Quote {
        text: String,
        nested: bool,
    },
    Math(String),
    Heading(u32, String),
    Code {
        language: String,
        text: String,
    },
    Table {
        header: Vec<String>,
        rows: Vec<Vec<String>>,
        aligns: Vec<TableAlign>,
    },
    Template(MarkdownTemplate),
    /// A line that is one image.
    Image {
        alt: String,
        url: String,
    },
}

#[derive(Debug, Default)]
pub(crate) struct BlockParser {
    pub blocks: Vec<Block>,
    para: Vec<String>,
    bullets: Vec<ListItem>,
    numbers: Vec<NumberedItem>,
    top_number: u32,
    nested_number: u32,
    quote: Vec<String>,
    quote_nested: bool,
    math: Option<Vec<String>>,
    /// The open math block ends with `\]`, not `$$`.
    math_bracket: bool,
    code: Option<Vec<String>>,
    code_language: String,
    table: Vec<String>,
}

/// `MarkdownView.parse`.
pub(crate) fn parse(text: &str) -> Vec<Block> {
    let mut parser = BlockParser::default();
    for line in split_line_feed(text) {
        parser.feed(line);
    }
    parser.finish()
}

impl BlockParser {
    /// Nothing is open: the lines that follow parse as they would in a new parser.
    pub fn is_clean(&self) -> bool {
        self.para.is_empty()
            && self.bullets.is_empty()
            && self.numbers.is_empty()
            && self.quote.is_empty()
            && self.table.is_empty()
            && self.math.is_none()
            && self.code.is_none()
            && self.top_number == 0
            && self.nested_number == 0
    }

    fn flush_para(&mut self) {
        if !self.para.is_empty() {
            self.blocks.push(Block::Paragraph(self.para.join(" ")));
            self.para.clear();
        }
    }

    fn flush_quote(&mut self) {
        if !self.quote.is_empty() {
            self.blocks.push(Block::Quote {
                text: self.quote.join(" "),
                nested: self.quote_nested,
            });
            self.quote.clear();
        }
    }

    /// Lists only: an open quote stays open.
    fn flush_items(&mut self) {
        if !self.bullets.is_empty() {
            self.blocks
                .push(Block::Bullet(std::mem::take(&mut self.bullets)));
        }
        if !self.numbers.is_empty() {
            self.blocks
                .push(Block::Numbered(std::mem::take(&mut self.numbers)));
        }
        self.top_number = 0;
        self.nested_number = 0;
    }

    fn flush_lists(&mut self) {
        self.flush_items();
        self.flush_quote();
    }

    fn flush_table(&mut self) {
        let table = std::mem::take(&mut self.table);
        if table.is_empty() {
            return;
        }
        if table.len() < 2 || !is_separator(&table[1]) {
            self.blocks.push(Block::Paragraph(table.join(" ")));
            return;
        }
        let owned = |cells: Vec<&str>| cells.into_iter().map(String::from).collect::<Vec<_>>();
        let header = owned(table_cells(&table[0]));
        let rows = table[2..].iter().map(|line| {
            let mut cells = owned(table_cells(line));
            cells.resize(header.len(), String::new());
            cells
        });
        let rows = rows.collect();
        let separators = table_cells(&table[1]);
        let align = |i: usize| {
            let cell = separators.get(i);
            cell.map_or(TableAlign::None, |c| TableAlign::parse(c))
        };
        self.blocks.push(Block::Table {
            aligns: (0..header.len()).map(align).collect(),
            header,
            rows,
        });
    }

    /// One line of the source, without its `\n`.
    pub fn feed(&mut self, raw: &str) {
        let line = trim(raw);
        if has_prefix(line, "```") {
            match self.code.take() {
                Some(lines) => self.blocks.push(Block::Code {
                    language: std::mem::take(&mut self.code_language),
                    text: lines.join("\n"),
                }),
                None => {
                    self.flush_para();
                    self.flush_lists();
                    self.flush_table();
                    self.code_language = trim(&line[3..]).to_string();
                    self.code = Some(Vec::new());
                }
            }
            return;
        }
        if let Some(code) = &mut self.code {
            code.push(raw.to_string());
            return;
        }
        if self.feed_math(line) {
            return;
        }
        if has_prefix(line, ">") {
            self.feed_quote(&line[1..]);
            return;
        }
        self.flush_quote();
        if has_prefix(line, "|") {
            self.flush_para();
            self.flush_lists();
            self.table.push(line.to_string());
            return;
        }
        self.flush_table();
        if line.is_empty() {
            self.flush_para();
            self.flush_lists();
            return;
        }
        if let Some(block) = single_line_block(line) {
            self.flush_para();
            self.flush_lists();
            self.blocks.push(block);
            return;
        }
        self.feed_text(raw, line);
    }

    /// `$$ … $$` or `\[ … \]`, on one line or several.
    fn feed_math(&mut self, line: &str) -> bool {
        let close = |bracket| if bracket { "\\]" } else { "$$" };
        if let Some(math) = &mut self.math {
            if has_suffix(line, close(self.math_bracket)) {
                let last = trim(&line[..line.len() - 2]);
                if !last.is_empty() {
                    math.push(last.to_string());
                }
                self.blocks.push(Block::Math(math.join(" ")));
                self.math = None;
            } else {
                math.push(line.to_string());
            }
            return true;
        }
        let dollars = has_prefix(line, "$$");
        if !dollars && !has_prefix(line, "\\[") {
            return false;
        }
        self.flush_para();
        self.flush_lists();
        self.flush_table();
        self.math_bracket = !dollars;
        let rest = &line[2..];
        if has_suffix(rest, close(self.math_bracket)) {
            let tex = trim(&rest[..rest.len() - 2]);
            self.blocks.push(Block::Math(tex.to_string()));
        } else {
            let first = trim(rest);
            self.math = Some(if first.is_empty() {
                Vec::new()
            } else {
                vec![first.to_string()]
            });
        }
        true
    }

    /// `> text`; `>> text` and `> > text` are nested.
    fn feed_quote(&mut self, body: &str) {
        self.flush_para();
        self.flush_table();
        if !self.bullets.is_empty() || !self.numbers.is_empty() {
            self.flush_items();
        }
        let after_space = body.trim_start_matches(' ');
        let nested = has_prefix(after_space, ">");
        let text = trim(if nested { &after_space[1..] } else { body });
        if nested != self.quote_nested {
            self.flush_quote();
        }
        self.quote_nested = nested;
        if !text.is_empty() {
            self.quote.push(text.to_string());
        }
    }

    /// List items, their continuation, and paragraph lines.
    fn feed_text(&mut self, raw: &str, line: &str) {
        let blank = raw.chars().take_while(|c| matches!(c, ' ' | '\t'));
        let indent: usize = blank.map(|c| if c == '\t' { 4 } else { 1 }).sum();
        if has_prefix(line, "- ") || has_prefix(line, "* ") {
            let text = &line[2..];
            self.flush_para();
            if !self.numbers.is_empty() && indent < 2 {
                self.flush_lists();
            }
            if self.numbers.is_empty() {
                let mut item = list_item(text);
                item.nested = indent >= 2 && !self.bullets.is_empty();
                self.bullets.push(item);
            } else {
                self.numbers.push(NumberedItem {
                    text: text.to_string(),
                    n: 0,
                    nested: true,
                    bullet: true,
                });
            }
            return;
        }
        if let Some(text) = numbered_text(line) {
            self.flush_para();
            if !self.bullets.is_empty() {
                self.flush_lists();
            }
            let nested = indent >= 2 && !self.numbers.is_empty();
            let n = if nested {
                self.nested_number += 1;
                self.nested_number
            } else {
                self.top_number += 1;
                self.nested_number = 0;
                self.top_number
            };
            self.numbers.push(NumberedItem {
                text: text.to_string(),
                n,
                nested,
                bullet: false,
            });
            return;
        }
        if raw.starts_with("  ") {
            let bullet = self.bullets.last_mut().map(|i| &mut i.text);
            if let Some(text) = bullet.or_else(|| self.numbers.last_mut().map(|i| &mut i.text)) {
                text.push(' ');
                text.push_str(line);
                return;
            }
        }
        self.flush_lists();
        self.para.push(line.to_string());
    }

    /// Closes what is still open and returns every block.
    pub fn finish(mut self) -> Vec<Block> {
        if let Some(lines) = self.code.take() {
            self.blocks.push(Block::Code {
                language: std::mem::take(&mut self.code_language),
                text: lines.join("\n"),
            });
        }
        if let Some(math) = self.math.take() {
            self.blocks.push(Block::Math(math.join(" ")));
        }
        self.flush_table();
        self.flush_para();
        self.flush_lists();
        self.blocks
    }
}

/// An image, a template directive or a title.
fn single_line_block(line: &str) -> Option<Block> {
    if has_prefix(line, "![")
        && let Some((alt, url)) = parse_image(line)
    {
        return Some(Block::Image { alt, url });
    }
    if has_prefix(line, "::")
        && let Some(template) = parse_directive(line)
    {
        return Some(Block::Template(template));
    }
    let level = leading_run(line, '#');
    (level > 0).then(|| Block::Heading(level as u32, trim(&line[level..]).to_string()))
}

/// `MarkdownImageBlock.parse`: `![alt](url)` alone on its line. A title after the url is dropped,
/// so a url with a space is cut.
pub(crate) fn parse_image(line: &str) -> Option<(String, String)> {
    let body = line.strip_prefix("![")?;
    if !has_suffix(line, ")") {
        return None;
    }
    // `](` may start right after `![`.
    let close = body.find("](")?;
    let (alt, target) = (&body[..close], &body[close + 2..]);
    let target = trim(target.strip_suffix(')')?);
    let target = target.split(' ').next().unwrap_or(target);
    if target.is_empty() || alt.contains(']') {
        return None;
    }
    Some((alt.to_string(), target.to_string()))
}

/// `listItem`: `[ ] ` and `[x] ` make a checkbox.
fn list_item(text: &str) -> ListItem {
    let mark = text.as_bytes().get(..3);
    let ends = text.len() == 3 || has_prefix(text.get(3..).unwrap_or(""), " ");
    let checked = match mark {
        Some(b"[ ]") if ends => Some(false),
        Some(b"[x]" | b"[X]") if ends => Some(true),
        _ => None,
    };
    ListItem {
        text: match checked {
            Some(_) => trim(&text[3..]).to_string(),
            None => text.to_string(),
        },
        checked,
        nested: false,
    }
}

/// Text after `<digits>. `. The number itself is not kept.
fn numbered_text(line: &str) -> Option<&str> {
    if !line.chars().next().is_some_and(is_number) {
        return None;
    }
    let dot = line.find('.')?;
    let digits = &line[..dot];
    let all_numbers = if digits.is_ascii() {
        digits.bytes().all(|b| b.is_ascii_digit())
    } else {
        // `isNumber` looks at the first scalar of each character.
        let numbers = digits.chars().filter(|c| is_number(*c)).count();
        numbers == count(digits)
    };
    let text = line[dot + 1..].strip_prefix(' ')?;
    all_numbers.then_some(text)
}

/// Nothing but spaces and tabs.
pub(crate) fn is_blank(s: &str) -> bool {
    s.chars().all(is_space)
}
