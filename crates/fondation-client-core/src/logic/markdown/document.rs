//! What the apps call: a whole Markdown text in, a tree ready to draw out. A reply that streams
//! goes through `MarkdownStream`, which sends back only the blocks that changed.

use std::sync::{Mutex, PoisonError};

use super::incremental::IncrementalParse;
use super::inline::{self, Run, Style};
use super::links::{
    MarkdownLink, MarkdownModel, MarkdownSkill, Names, model_mentions, model_url, resolve_model,
    skill_mentions, skill_url, target,
};
use super::parser::{Block, parse};
use super::table::{self, TableAlign};
use super::template::MarkdownTemplate;
use super::{large, math};
use crate::logic::swift_text::utf16_len;

/// A styled part of a `MarkdownText`. Offsets are UTF-16 units; parts without a style are not
/// listed, parts do not overlap.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownSpan {
    pub start: u32,
    pub end: u32,
    pub bold: bool,
    pub italic: bool,
    pub strike: bool,
    pub code: bool,
    pub link: Option<MarkdownLink>,
    /// Address of an inline image; the text of the span is its alternative text.
    pub image: Option<String>,
}

/// One line of inline Markdown: the text to draw and its styles.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownText {
    pub text: String,
    pub spans: Vec<MarkdownSpan>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownBullet {
    pub text: MarkdownText,
    /// None: a bullet. A checked item is muted and struck.
    pub checked: Option<bool>,
    pub nested: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownNumbered {
    pub text: MarkdownText,
    pub number: u32,
    pub nested: bool,
    /// Drawn with a nested bullet instead of the number.
    pub bullet: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownTableColumn {
    pub header: MarkdownText,
    /// Leading, center or trailing.
    pub align: TableAlign,
    /// Digits of the same width.
    pub numeric: bool,
    /// May wrap (`markdown_table_widths`).
    pub compressible: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownTable {
    pub columns: Vec<MarkdownTableColumn>,
    pub rows: Vec<Vec<MarkdownText>>,
    /// For a screen reader, header first: "Row 1: a, b".
    pub row_labels: Vec<String>,
    /// The table as Markdown, for `markdown_table_export`.
    pub markdown: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownCodeKind {
    Plain,
    /// "Run in terminal" is offered.
    Shell,
    /// Drawn with `mermaid_diagram`.
    Mermaid,
    /// "Show rendered markdown" is offered.
    Markdown,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownBlock {
    Paragraph {
        text: MarkdownText,
    },
    Bullets {
        items: Vec<MarkdownBullet>,
    },
    Numbered {
        items: Vec<MarkdownNumbered>,
    },
    Quote {
        text: MarkdownText,
        nested: bool,
    },
    /// `shown` is the formula to draw; `source` its TeX, read aloud as "Math: <source>".
    Math {
        shown: String,
        source: String,
    },
    Heading {
        level: u32,
        text: MarkdownText,
    },
    Code {
        /// As written after the fence; the header shows "text" when it is empty.
        language: String,
        code: String,
        kind: MarkdownCodeKind,
    },
    Table {
        table: MarkdownTable,
    },
    Template {
        template: MarkdownTemplate,
    },
    Image {
        alt: String,
        url: String,
    },
}

/// How a text is read.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownOptions {
    /// "Render math": TeX as Unicode text. The setting is off by default on the iPhone and on by
    /// default on the Mac.
    pub render_math: bool,
    /// Skills whose `$name` becomes a link (iPhone; empty on the Mac).
    pub skills: Vec<MarkdownSkill>,
    /// Models whose `model:<instance>/<model>` gets a label.
    pub models: Vec<MarkdownModel>,
    /// Make links of the model references (iPhone; the Mac leaves the text).
    pub link_models: bool,
}

/// A whole text.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownDocument {
    pub blocks: Vec<MarkdownBlock>,
    /// Addresses of the image blocks, in order: the pages of the image viewer.
    pub images: Vec<String>,
}

/// The blocks of a streaming text that changed: replace everything from `from` on by `blocks`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownUpdate {
    pub from: u32,
    pub blocks: Vec<MarkdownBlock>,
    /// Blocks of the whole text now.
    pub total: u32,
    /// Leading blocks that will not change again while the text grows: their size can be kept.
    pub stable: u32,
}

pub(crate) struct Renderer {
    names: Names,
    render_math: bool,
    link_models: bool,
}

impl Renderer {
    pub fn new(options: MarkdownOptions) -> Self {
        Self {
            names: Names::new(options.skills, options.models),
            render_math: options.render_math,
            link_models: options.link_models,
        }
    }

    pub fn block(&self, block: &Block) -> MarkdownBlock {
        match block {
            Block::Paragraph(s) => MarkdownBlock::Paragraph { text: self.text(s) },
            Block::Bullet(items) => MarkdownBlock::Bullets {
                items: items
                    .iter()
                    .map(|i| MarkdownBullet {
                        text: self.text(&i.text),
                        checked: i.checked,
                        nested: i.nested,
                    })
                    .collect(),
            },
            Block::Numbered(items) => MarkdownBlock::Numbered {
                items: items
                    .iter()
                    .map(|i| MarkdownNumbered {
                        text: self.text(&i.text),
                        number: i.n,
                        nested: i.nested,
                        bullet: i.bullet,
                    })
                    .collect(),
            },
            Block::Quote { text, nested } => MarkdownBlock::Quote {
                text: self.text(text),
                nested: *nested,
            },
            Block::Math(tex) => MarkdownBlock::Math {
                shown: if self.render_math {
                    math::render(tex)
                } else {
                    tex.clone()
                },
                source: tex.clone(),
            },
            Block::Heading(level, s) => MarkdownBlock::Heading {
                level: *level,
                text: self.text(s),
            },
            Block::Code { language, text } => MarkdownBlock::Code {
                kind: code_kind(language),
                language: language.clone(),
                code: text.clone(),
            },
            Block::Table {
                header,
                rows,
                aligns,
            } => MarkdownBlock::Table {
                table: self.table(header, rows, aligns),
            },
            Block::Template(t) => MarkdownBlock::Template {
                template: t.clone(),
            },
            Block::Image { alt, url } => MarkdownBlock::Image {
                alt: alt.clone(),
                url: url.clone(),
            },
        }
    }

    fn table(
        &self,
        header: &[String],
        rows: &[Vec<String>],
        aligns: &[TableAlign],
    ) -> MarkdownTable {
        let column = |(c, h): (usize, &String)| {
            let numeric = table::numeric(rows, c);
            MarkdownTableColumn {
                header: self.cell(h),
                align: table::effective(aligns, c, numeric),
                numeric,
                compressible: table::compressible(rows, c),
            }
        };
        MarkdownTable {
            columns: header.iter().enumerate().map(column).collect(),
            rows: rows
                .iter()
                .map(|r| r.iter().map(|s| self.cell(s)).collect())
                .collect(),
            row_labels: table::row_labels(header, rows),
            markdown: table::to_markdown(header, rows, aligns),
        }
    }

    fn inline(&self, s: &str) -> Vec<Run> {
        if self.render_math {
            inline::parse(&math::inline_markdown(s))
        } else {
            inline::parse(s)
        }
    }

    /// A table cell: skills and model references stay text, as in Swift.
    fn cell(&self, s: &str) -> MarkdownText {
        self.finish(self.inline(s))
    }

    /// Text outside tables.
    pub fn text(&self, s: &str) -> MarkdownText {
        let mut runs = self.inline(s);
        if self.link_models && s.contains("model:") {
            runs = self.with_models(runs);
        }
        if !self.names.skills.is_empty() && s.contains('$') {
            runs = self.with_skills(runs);
        }
        self.finish(runs)
    }

    /// A model reference outside code becomes a link titled by the label of the model.
    fn with_models(&self, runs: Vec<Run>) -> Vec<Run> {
        let text: String = runs.iter().map(|r| r.text.as_str()).collect();
        replace(runs, &model_mentions(&text), |range, style| {
            let source = &text[range.0..range.1];
            let model = resolve_model(source, &self.names)?;
            let super::links::MarkdownLinkTarget::Model { label, .. } = model else {
                return None;
            };
            let style = Style {
                link: Some(model_url(source)),
                ..style.clone()
            };
            (!style.code).then_some(Run { text: label, style })
        })
    }

    /// `$name` of a known skill becomes a link, outside code and links.
    fn with_skills(&self, runs: Vec<Run>) -> Vec<Run> {
        let text: String = runs.iter().map(|r| r.text.as_str()).collect();
        let found = skill_mentions(&text, &self.names);
        let ranges: Vec<_> = found.iter().map(|(from, to, _)| (*from, *to)).collect();
        replace(runs, &ranges, |range, style| {
            let name = &text[range.0 + 1..range.1];
            if style.code || style.link.is_some() {
                return None;
            }
            Some(Run {
                text: text[range.0..range.1].to_string(),
                style: Style {
                    link: Some(skill_url(name)),
                    ..style.clone()
                },
            })
        })
    }

    fn finish(&self, runs: Vec<Run>) -> MarkdownText {
        let mut out = MarkdownText::default();
        let mut at = 0;
        for run in runs {
            let start = at;
            at += utf16_len(&run.text);
            out.text.push_str(&run.text);
            if run.style == Style::default() {
                continue;
            }
            let link = run.style.link.map(|url| MarkdownLink {
                target: target(&url, &self.names),
                url,
            });
            out.spans.push(MarkdownSpan {
                start,
                end: at,
                bold: run.style.bold,
                italic: run.style.italic,
                strike: run.style.strike,
                code: run.style.code,
                link,
                image: run.style.image,
            });
        }
        out
    }
}

/// Replaces byte ranges of the text of the runs. `make` gets a range and the style where it starts;
/// none leaves the range as it is.
fn replace(
    runs: Vec<Run>,
    ranges: &[(usize, usize)],
    make: impl Fn((usize, usize), &Style) -> Option<Run>,
) -> Vec<Run> {
    if ranges.is_empty() {
        return runs;
    }
    let mut out: Vec<Run> = Vec::with_capacity(runs.len() + ranges.len());
    let mut ranges = ranges.iter().copied().peekable();
    let mut at = 0;
    // End of the range replaced last: what it covers of the next runs is dropped.
    let mut covered = 0;
    for run in runs {
        let end = at + run.text.len();
        let mut from = at.max(covered).min(end);
        while let Some(range) = ranges.next_if(|r| r.0 < end) {
            let Some(new) = make(range, &run.style) else {
                continue;
            };
            if range.0 > from {
                out.push(Run {
                    text: run.text[from - at..range.0 - at].to_string(),
                    style: run.style.clone(),
                });
            }
            out.push(new);
            covered = range.1;
            from = covered.min(end);
        }
        if from < end {
            out.push(Run {
                text: run.text[from - at..].to_string(),
                style: run.style,
            });
        }
        at = end;
    }
    out
}

fn code_kind(language: &str) -> MarkdownCodeKind {
    match language.to_lowercase().as_str() {
        "mermaid" => MarkdownCodeKind::Mermaid,
        "markdown" | "md" => MarkdownCodeKind::Markdown,
        "sh" | "bash" | "zsh" | "shell" | "console" | "shellscript" | "fish" => {
            MarkdownCodeKind::Shell
        }
        _ => MarkdownCodeKind::Plain,
    }
}

/// Reads a whole text. Call it off the UI thread for a text `markdown_large_preview` speaks of.
#[uniffi::export]
pub fn markdown_document(text: String, options: MarkdownOptions) -> MarkdownDocument {
    let renderer = Renderer::new(options);
    let blocks = parse(&text);
    let images = blocks.iter().filter_map(|b| match b {
        Block::Image { url, .. } => Some(url.clone()),
        _ => None,
    });
    MarkdownDocument {
        images: images.collect(),
        blocks: blocks.iter().map(|b| renderer.block(b)).collect(),
    }
}

/// One line of inline Markdown.
#[uniffi::export]
pub fn markdown_inline(text: String, options: MarkdownOptions) -> MarkdownText {
    Renderer::new(options).text(&text)
}

/// The text to show at once in place of a message over 200,000 bytes; none for a smaller one, and
/// for one that streamed here (its `MarkdownStream` has the blocks).
#[uniffi::export]
pub fn markdown_large_preview(text: String) -> Option<large::MarkdownLargePreview> {
    large::preview(&text)
}

/// A reply while it streams. Each update parses only the lines after the last finished block and
/// returns only the blocks that changed; the blocks are always those of `markdown_document` for the
/// same text.
#[derive(uniffi::Object)]
pub struct MarkdownStream {
    renderer: Renderer,
    parse: Mutex<IncrementalParse>,
}

#[uniffi::export]
impl MarkdownStream {
    #[uniffi::constructor]
    pub fn new(options: MarkdownOptions) -> Self {
        Self {
            renderer: Renderer::new(options),
            parse: Mutex::default(),
        }
    }

    /// The whole text so far. A text that does not continue the last one starts over.
    pub fn update(&self, text: String) -> MarkdownUpdate {
        self.apply(|p| p.update(&text))
    }

    /// The text grew: cheaper than `update`, the text before does not cross the FFI again.
    pub fn append(&self, delta: String) -> MarkdownUpdate {
        self.apply(|p| p.append(&delta))
    }
}

impl MarkdownStream {
    fn apply(&self, change: impl FnOnce(&mut IncrementalParse)) -> MarkdownUpdate {
        let mut parse = self.parse.lock().unwrap_or_else(PoisonError::into_inner);
        change(&mut parse);
        let from = parse.changed_from;
        MarkdownUpdate {
            from: from as u32,
            blocks: parse.blocks[from..]
                .iter()
                .map(|b| self.renderer.block(b))
                .collect(),
            total: parse.blocks.len() as u32,
            stable: parse.stable as u32,
        }
    }
}
