//! Light syntax colors of the file viewers (`SourceSyntaxHighlighter.swift`), line by line. The code
//! blocks of a reply and the lines of a diff have no colors on Apple.

use super::keywords;
use crate::logic::swift_text::{is_number, last_path_component, path_extension, utf16_len};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SyntaxKind {
    Keyword,
    String,
    Number,
    Comment,
    Type,
}

/// A colored part of a line, in UTF-16 units. The rest of the line has the plain color.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyntaxSpan {
    pub start: u32,
    pub end: u32,
    pub kind: SyntaxKind,
}

/// Colors as `0xRRGGBB`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyntaxPalette {
    pub plain: u32,
    pub keyword: u32,
    pub string: u32,
    pub number: u32,
    pub comment: u32,
    pub type_name: u32,
}

/// Rules of a family of languages.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Language {
    line_comment: Option<&'static str>,
    block: Option<(&'static str, &'static str)>,
    keywords: &'static [&'static str],
    types: bool,
}

/// Close to GitHub Dark and GitHub Light.
#[uniffi::export]
pub fn syntax_palette(dark: bool) -> SyntaxPalette {
    // Swift gives fractions with two decimals; these are their nearest bytes.
    if dark {
        SyntaxPalette {
            plain: 0xE6EBF0,
            keyword: 0xFF7A73,
            string: 0xA6D6FF,
            number: 0x78BFFF,
            comment: 0x8C949E,
            type_name: 0xD1A8FF,
        }
    } else {
        SyntaxPalette {
            plain: 0x24292E,
            keyword: 0xCF212E,
            string: 0x0A3069,
            number: 0x054FAD,
            comment: 0x6E7882,
            type_name: 0x824FDE,
        }
    }
}

/// Whether a file has colors, by its name (the files list shows a code icon for it).
#[uniffi::export]
pub fn syntax_is_known(path: String) -> bool {
    language(&path).is_some()
}

/// The colored parts of every line of a file. A plain text gives empty lines.
#[uniffi::export]
pub fn syntax_highlight(path: String, text: String) -> Vec<Vec<SyntaxSpan>> {
    let language = language(&path);
    let mut inside = false;
    let line = |line: &str| {
        let Some(language) = &language else {
            return Vec::new();
        };
        let spans = highlight(line, language, inside);
        inside = ends_inside_block(line, language, inside);
        spans
    };
    text.split('\n').map(line).collect()
}

/// `language(forPath:)`.
pub(crate) fn language(path: &str) -> Option<Language> {
    let c_style = Some(("/*", "*/"));
    let of = |line_comment, block, keywords, types| {
        Some(Language {
            line_comment,
            block,
            keywords,
            types,
        })
    };
    let slashes = |keywords| of(Some("//"), c_style, keywords, true);
    match path_extension(path).to_lowercase().as_str() {
        "swift" => slashes(keywords::SWIFT),
        "rs" => slashes(keywords::RUST),
        "ts" | "tsx" | "js" | "jsx" | "mjs" | "cjs" => slashes(keywords::JS),
        "go" => slashes(keywords::GO),
        "kt" | "kts" | "java" | "c" | "h" | "m" | "mm" | "cpp" | "cc" | "hpp" | "cs" | "dart"
        | "scala" => slashes(keywords::C_FAMILY),
        "py" => of(Some("#"), None, keywords::PYTHON, true),
        "rb" => of(Some("#"), None, keywords::RUBY, true),
        "sh" | "bash" | "zsh" | "fish" => of(Some("#"), None, keywords::SHELL, false),
        "toml" | "yml" | "yaml" | "ini" | "conf" | "properties" => of(
            Some("#"),
            None,
            &["true", "false", "null", "yes", "no"],
            false,
        ),
        "json" | "jsonc" => of(Some("//"), c_style, &["true", "false", "null"], false),
        "sql" => of(Some("--"), c_style, keywords::SQL, false),
        "css" => of(None, c_style, &[], false),
        "scss" | "less" => of(Some("//"), c_style, &[], false),
        "html" | "htm" | "xml" | "svg" | "plist" | "xhtml" => {
            of(None, Some(("<!--", "-->")), &[], false)
        }
        _ => {
            let name = last_path_component(path).to_lowercase();
            let shell = matches!(name.as_str(), "dockerfile" | "makefile" | ".gitignore");
            if shell || name.starts_with(".env") {
                of(Some("#"), None, keywords::SHELL, false)
            } else {
                None
            }
        }
    }
}

/// Whether the line after this one starts inside a block comment.
fn ends_inside_block(line: &str, language: &Language, start_inside: bool) -> bool {
    let Some((open, close)) = language.block else {
        return false;
    };
    let mut inside = start_inside;
    let mut quote = None;
    let mut rest = line;
    while let Some(c) = rest.chars().next() {
        let mut step = c.len_utf8();
        if inside {
            if rest.starts_with(close) {
                inside = false;
                step = close.len();
            }
        } else if let Some(q) = quote {
            if c == '\\' {
                step += rest[1..].chars().next().map_or(0, char::len_utf8);
            } else if c == q {
                quote = None;
            }
        } else if language.line_comment.is_some_and(|l| rest.starts_with(l)) {
            return false;
        } else if rest.starts_with(open) {
            inside = true;
            step = open.len();
        } else if matches!(c, '"' | '\'' | '`') {
            quote = Some(c);
        }
        rest = &rest[step..];
    }
    inside
}

fn is_ident(c: char) -> bool {
    c.is_alphabetic() || is_number(c) || c == '_'
}

/// Collects spans; `at` follows the reading in UTF-16 units.
struct Line<'a> {
    text: &'a str,
    spans: Vec<SyntaxSpan>,
    bytes: usize,
    units: u32,
}

impl Line<'_> {
    fn mark(&mut self, from: usize, to: usize, kind: SyntaxKind) {
        let start = self.units + utf16_len(&self.text[self.bytes..from]);
        let end = start + utf16_len(&self.text[from..to]);
        self.bytes = to;
        self.units = end;
        if end > start {
            self.spans.push(SyntaxSpan { start, end, kind });
        }
    }
}

/// `highlight`: `inside` says whether the line starts in a block comment.
pub(crate) fn highlight(text: &str, language: &Language, inside: bool) -> Vec<SyntaxSpan> {
    let mut line = Line {
        text,
        spans: Vec::new(),
        bytes: 0,
        units: 0,
    };
    let mut i = 0;
    if inside && let Some((_, close)) = language.block {
        let end = text.find(close).map(|at| at + close.len());
        line.mark(0, end.unwrap_or(text.len()), SyntaxKind::Comment);
        i = end.unwrap_or(text.len());
    }
    let mut before: Option<char> = text[..i].chars().next_back();
    while let Some(c) = text[i..].chars().next() {
        let rest = &text[i..];
        let starts_word = !before.is_some_and(is_ident);
        let mut end = i + c.len_utf8();
        if language.line_comment.is_some_and(|l| rest.starts_with(l)) {
            line.mark(i, text.len(), SyntaxKind::Comment);
            break;
        } else if let Some((open, close)) = language.block
            && rest.starts_with(open)
        {
            let from = i + open.len();
            let close_at = text[from..].find(close).map(|at| from + at + close.len());
            end = close_at.unwrap_or(text.len());
            line.mark(i, end, SyntaxKind::Comment);
        } else if let Some(literal) = string_end(rest, c) {
            end = i + literal;
            line.mark(i, end, SyntaxKind::String);
        } else if is_number(c) && starts_word {
            let is_part = |c: char| is_hex(c) || matches!(c, '.' | '_' | 'x');
            let len = rest.len() - rest.trim_start_matches(is_part).len();
            // Swift goes on with an empty number here and never ends on a digit that is not
            // hexadecimal (a Chinese numeral): it is plain text.
            if len > 0 {
                end = i + len;
                line.mark(i, end, SyntaxKind::Number);
            }
        } else if starts_word && (c.is_alphabetic() || matches!(c, '_' | '@' | '#')) {
            // `@` and `#` start a word but do not belong to one: Swift reads an empty word and
            // hangs; here the sign is part of the word, so `@State` and `#if` are keywords.
            let tail = rest[c.len_utf8()..].trim_start_matches(is_ident);
            end = text.len() - tail.len();
            let word = &text[i..end];
            if language.keywords.contains(&word) {
                line.mark(i, end, SyntaxKind::Keyword);
            } else if language.types && c.is_uppercase() && word.chars().nth(1).is_some() {
                line.mark(i, end, SyntaxKind::Type);
            }
        }
        before = text[..end].chars().next_back();
        i = end;
    }
    line.spans
}

fn is_hex(c: char) -> bool {
    c.is_ascii_hexdigit()
        || matches!(c, '\u{FF10}'..='\u{FF19}' | '\u{FF21}'..='\u{FF26}' | '\u{FF41}'..='\u{FF46}')
}

/// Length of the string literal `s` starts with. A quote that never closes is not a string (a Rust
/// lifetime, an apostrophe), except `"`.
fn string_end(s: &str, quote: char) -> Option<usize> {
    if !matches!(quote, '"' | '\'' | '`') {
        return None;
    }
    let mut escaped = false;
    for (at, c) in s.char_indices().skip(1) {
        if escaped {
            escaped = false;
        } else if c == '\\' {
            escaped = true;
        } else if c == quote {
            return Some(at + 1);
        }
    }
    (quote == '"').then_some(s.len())
}
