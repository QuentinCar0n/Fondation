//! Light syntax coloring of the file viewers (`SourceSyntaxHighlighter.swift`). One call colors
//! a whole file.

use std::collections::HashSet;

use unicode_segmentation::UnicodeSegmentation;

use super::highlight_words as words;
use crate::logic::swift;
use crate::logic::swift_text::{last_path_component, path_extension};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SyntaxKind {
    Plain,
    Keyword,
    String,
    Number,
    Comment,
    Type,
}

/// A run of one color. The runs of a line follow each other from its start.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct SyntaxSpan {
    /// UTF-16 units.
    pub length: u32,
    pub kind: SyntaxKind,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyntaxLine {
    /// Without its line break.
    pub text: String,
    /// Empty for an empty line or plain text: the whole line is `Plain`.
    pub spans: Vec<SyntaxSpan>,
}

/// Colors of a palette, 0xRRGGBB (close to GitHub's).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyntaxPalette {
    pub plain: u32,
    pub keyword: u32,
    pub string: u32,
    pub number: u32,
    pub comment: u32,
    pub type_name: u32,
}

#[uniffi::export]
pub fn syntax_palette(dark: bool) -> SyntaxPalette {
    // The Swift palette is written in hundredths.
    let rgb = |c: [u32; 3]| {
        c.iter()
            .fold(0, |v, x| (v << 8) | (f64::from(*x) * 2.55).round() as u32)
    };
    if dark {
        SyntaxPalette {
            plain: rgb([90, 92, 94]),
            keyword: rgb([100, 48, 45]),
            string: rgb([65, 84, 100]),
            number: rgb([47, 75, 100]),
            comment: rgb([55, 58, 62]),
            type_name: rgb([82, 66, 100]),
        }
    } else {
        SyntaxPalette {
            plain: rgb([14, 16, 18]),
            keyword: rgb([81, 13, 18]),
            string: rgb([4, 19, 41]),
            number: rgb([2, 31, 68]),
            comment: rgb([43, 47, 51]),
            type_name: rgb([51, 31, 87]),
        }
    }
}

struct Language {
    line_comments: &'static [&'static str],
    block: Option<(&'static str, &'static str)>,
    keywords: HashSet<&'static str>,
    colors_types: bool,
}

const C_STYLE: Option<(&str, &str)> = Some(("/*", "*/"));

fn language(path: &str) -> Option<Language> {
    let name = last_path_component(path).to_lowercase();
    let ext = path_extension(&name);
    type Rule = (
        &'static [&'static str],
        Option<(&'static str, &'static str)>,
        &'static [&'static str],
        bool,
    );
    const SLASHES: &[&str] = &["//"];
    const HASH: &[&str] = &["#"];
    let rule: Rule = match ext {
        "swift" => (SLASHES, C_STYLE, words::SWIFT, true),
        "rs" => (SLASHES, C_STYLE, words::RUST, true),
        "ts" | "tsx" | "js" | "jsx" | "mjs" | "cjs" => (SLASHES, C_STYLE, words::JS, true),
        "go" => (SLASHES, C_STYLE, words::GO, true),
        "kt" | "kts" | "java" | "c" | "h" | "m" | "mm" | "cpp" | "cc" | "hpp" | "cs" | "dart"
        | "scala" => (SLASHES, C_STYLE, words::C_FAMILY, true),
        "py" => (HASH, None, words::PYTHON, true),
        "rb" => (HASH, None, words::RUBY, true),
        "sh" | "bash" | "zsh" | "fish" => (HASH, None, words::SHELL, false),
        "toml" | "yml" | "yaml" | "ini" | "conf" | "properties" => {
            (HASH, None, &["true", "false", "null", "yes", "no"], false)
        }
        "json" | "jsonc" => (SLASHES, C_STYLE, &["true", "false", "null"], false),
        "sql" => (&["--"], C_STYLE, words::SQL, false),
        "css" => (&[], C_STYLE, &[], false),
        "scss" | "less" => (SLASHES, C_STYLE, &[], false),
        "html" | "htm" | "xml" | "svg" | "plist" | "xhtml" => {
            (&[], Some(("<!--", "-->")), &[], false)
        }
        _ if name == "dockerfile"
            || name == "makefile"
            || name.starts_with(".env")
            || name == ".gitignore" =>
        {
            (HASH, None, words::SHELL, false)
        }
        _ => return None,
    };
    Some(Language {
        line_comments: rule.0,
        block: rule.1,
        keywords: rule.2.iter().copied().collect(),
        colors_types: rule.3,
    })
}

/// A line as Swift characters.
struct Chars<'a> {
    text: &'a str,
    /// Byte offset of each character, then the length of the text.
    at: Vec<usize>,
}

impl<'a> Chars<'a> {
    fn new(text: &'a str) -> Self {
        let mut at: Vec<usize> = if text.is_ascii() && !text.contains('\r') {
            (0..text.len()).collect()
        } else {
            text.grapheme_indices(true).map(|(i, _)| i).collect()
        };
        at.push(text.len());
        Chars { text, at }
    }
    fn len(&self) -> usize {
        self.at.len() - 1
    }
    fn get(&self, i: usize) -> &'a str {
        &self.text[self.at[i]..self.at[i + 1]]
    }
    fn first(&self, i: usize) -> char {
        self.text[self.at[i]..].chars().next().unwrap_or('\0')
    }
    fn slice(&self, a: usize, b: usize) -> &'a str {
        &self.text[self.at[a]..self.at[b]]
    }
    /// `line[i...].hasPrefix(token)`, for an ASCII token.
    fn starts(&self, i: usize, token: &str) -> bool {
        i + token.len() <= self.len()
            && self.at[i + token.len()] == self.at[i] + token.len()
            && self.text[self.at[i]..].starts_with(token)
    }
    /// End of the first `token` at or after `i`.
    fn end_of(&self, i: usize, token: &str) -> Option<usize> {
        (i..self.len())
            .find(|j| self.starts(*j, token))
            .map(|j| j + token.len())
    }
}

fn is_ident(c: char) -> bool {
    swift::is_letter(c) || swift::is_number(c) || c == '_'
}

fn is_quote(c: &str) -> bool {
    matches!(c, "\"" | "'" | "`")
}

/// Whether the next line starts inside a block comment.
fn ends_inside(line: &Chars, start: bool, lang: &Language, (open, close): (&str, &str)) -> bool {
    let mut inside = start;
    let mut quote: Option<&str> = None;
    let mut i = 0;
    while i < line.len() {
        if inside {
            if line.starts(i, close) {
                inside = false;
                i += close.len();
                continue;
            }
        } else if let Some(q) = quote {
            if line.get(i) == "\\" {
                i += 2;
                continue;
            }
            if line.get(i) == q {
                quote = None;
            }
        } else {
            if lang.line_comments.iter().any(|t| line.starts(i, t)) {
                return false;
            }
            if line.starts(i, open) {
                inside = true;
                i += open.len();
                continue;
            }
            if is_quote(line.get(i)) {
                quote = Some(line.get(i));
            }
        }
        i += 1;
    }
    inside
}

fn color(line: &Chars, lang: &Language, starts_in_comment: bool) -> Vec<SyntaxSpan> {
    let n = line.len();
    let mut out: Vec<SyntaxSpan> = Vec::new();
    let mut emit = |a: usize, b: usize, kind: SyntaxKind| {
        let length = swift::utf16_len(line.slice(a, b));
        match out.last_mut() {
            _ if length == 0 => {}
            Some(last) if last.kind == kind => last.length += length,
            _ => out.push(SyntaxSpan { length, kind }),
        }
    };
    let mut i = 0;
    if let (true, Some((_, close))) = (starts_in_comment, lang.block) {
        i = line.end_of(0, close).unwrap_or(n);
        emit(0, i, SyntaxKind::Comment);
    }
    let mut plain = i;
    while i < n {
        let c = line.first(i);
        let starts_word = i == 0 || !is_ident(line.first(i - 1));
        // Every branch that colors gives the end and the kind of its run.
        let run = if lang.line_comments.iter().any(|t| line.starts(i, t)) {
            Some((n, SyntaxKind::Comment))
        } else if let Some((open, close)) = lang.block.filter(|b| line.starts(i, b.0)) {
            let end = line.end_of(i + open.len(), close).unwrap_or(n);
            Some((end, SyntaxKind::Comment))
        } else {
            string_end(line, i).map(|end| (end, SyntaxKind::String))
        };
        let run = run.or_else(|| {
            if !starts_word || !swift::is_number(c) {
                return None;
            }
            let end = (i..n)
                .find(|j| {
                    let c = line.first(*j);
                    !(c.is_ascii_hexdigit() || matches!(c, '.' | '_' | 'x'))
                })
                .unwrap_or(n);
            // A digit that is not hexadecimal (another script) colors nothing: step over it.
            (end > i).then_some((end, SyntaxKind::Number))
        });
        if let Some((end, kind)) = run {
            emit(plain, i, SyntaxKind::Plain);
            emit(i, end, kind);
            (i, plain) = (end, end);
            continue;
        }
        if starts_word && (swift::is_letter(c) || matches!(c, '_' | '@' | '#')) {
            // The sigil belongs to the word (`@State`, `#include`). The Swift loop starts at the
            // sigil, which is no identifier character, and never ends.
            let end = (i + 1..n).find(|j| !is_ident(line.first(*j))).unwrap_or(n);
            let word = line.slice(i, end);
            let kind = if lang.keywords.contains(word) {
                Some(SyntaxKind::Keyword)
            } else if lang.colors_types && c.is_uppercase() && end - i > 1 {
                Some(SyntaxKind::Type)
            } else {
                None
            };
            if let Some(kind) = kind {
                emit(plain, i, SyntaxKind::Plain);
                emit(i, end, kind);
                plain = end;
            }
            i = end;
            continue;
        }
        i += 1;
    }
    emit(plain, n, SyntaxKind::Plain);
    out
}

/// End of the string that opens at `i`. A lone `'` or a back quote is not a string (Rust
/// lifetimes, English); an open `"` colors to the end of the line.
fn string_end(line: &Chars, i: usize) -> Option<usize> {
    let quote = line.get(i);
    if !is_quote(quote) {
        return None;
    }
    let mut j = i + 1;
    while j < line.len() {
        if line.get(j) == "\\" {
            j += 2;
            continue;
        }
        if line.get(j) == quote {
            return Some(j + 1);
        }
        j += 1;
    }
    (quote == "\"").then_some(line.len())
}

/// Colors a file. The language comes from the path; another file stays plain.
#[uniffi::export]
pub fn highlight_source(path: String, text: String) -> Vec<SyntaxLine> {
    let lang = language(&path);
    let mut inside = false;
    swift::split_line_feed(&text)
        .map(|line| {
            let spans = match &lang {
                Some(l) if !line.is_empty() => {
                    let chars = Chars::new(line);
                    let spans = color(&chars, l, inside);
                    if let Some(block) = l.block {
                        inside = ends_inside(&chars, inside, l, block);
                    }
                    spans
                }
                _ => Vec::new(),
            };
            SyntaxLine {
                text: line.into(),
                spans,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use SyntaxKind::{Comment, Keyword, Number, Plain, String as Quoted, Type};

    /// The colored runs of one line, plain ones left out.
    fn runs(path: &str, text: &str) -> Vec<Vec<(String, SyntaxKind)>> {
        highlight_source(path.into(), text.into())
            .iter()
            .map(|l| {
                let units: Vec<u16> = l.text.encode_utf16().collect();
                let mut at = 0;
                let mut out = vec![];
                for s in &l.spans {
                    let end = at + s.length as usize;
                    if s.kind != Plain {
                        out.push((String::from_utf16(&units[at..end]).unwrap(), s.kind));
                    }
                    at = end;
                }
                assert!(l.spans.is_empty() || at == units.len(), "{}", l.text);
                out
            })
            .collect()
    }
    fn one(path: &str, text: &str) -> Vec<(String, SyntaxKind)> {
        runs(path, text).remove(0)
    }
    fn s(v: &[(&str, SyntaxKind)]) -> Vec<(String, SyntaxKind)> {
        v.iter().map(|(t, k)| (t.to_string(), *k)).collect()
    }

    #[test]
    fn the_path_picks_the_language() {
        for plain in ["notes.txt", "README", "a.md", ".swift"] {
            assert!(language(plain).is_none(), "{plain}");
        }
        for known in [
            "a/B.SWIFT",
            "Dockerfile",
            "x/makefile",
            ".env.local",
            ".gitignore",
            "a.b.rs",
        ] {
            assert!(language(known).is_some(), "{known}");
        }
        assert!(language("a.css").unwrap().line_comments.is_empty());
        assert_eq!(language("a.less").unwrap().line_comments, ["//"]);
    }

    #[test]
    fn words_types_numbers_and_strings() {
        assert_eq!(
            one(
                "a.swift",
                r#"@State let x = Foo(0x1F, 3.14, "a\"b") // done"#
            ),
            s(&[
                ("@State", Keyword),
                ("let", Keyword),
                ("Foo", Type),
                ("0x1F", Number),
                ("3.14", Number),
                (r#""a\"b""#, Quoted),
                ("// done", Comment),
            ])
        );
        // A sigil matches only when listed with its word; one letter is not a type.
        assert_eq!(one("a.swift", "@Other T x1"), s(&[]));
        assert_eq!(one("a.py", "@property"), s(&[]));
    }

    #[test]
    fn a_lone_apostrophe_is_not_a_string() {
        assert_eq!(
            one("a.rs", "fn f<'a>(x: &'a str)"),
            s(&[("fn", Keyword), ("'a>(x: &'", Quoted)])
        );
        assert_eq!(one("a.rs", "// it's"), s(&[("// it's", Comment)]));
        assert_eq!(one("a.rs", "x('a"), s(&[]));
        assert_eq!(one("a.js", "x = \"open"), s(&[("\"open", Quoted)]));
    }

    #[test]
    fn block_comments_span_lines() {
        assert_eq!(
            runs("a.go", "x /* one\ntwo\nthree */ func /* a */ y\nz"),
            [
                s(&[("/* one", Comment)]),
                s(&[("two", Comment)]),
                s(&[
                    ("three */", Comment),
                    ("func", Keyword),
                    ("/* a */", Comment)
                ]),
                s(&[]),
            ]
        );
        // A marker in a string or after a line comment opens nothing.
        assert_eq!(runs("a.go", "\"/*\"\n// /*\nx")[2], s(&[]));
        assert_eq!(
            runs("a.html", "<!-- a\nb --><b>")[1],
            s(&[("b -->", Comment)])
        );
    }

    #[test]
    fn lengths_are_utf16_units() {
        assert_eq!(
            one("a.py", "é = \"👩\u{200d}💻\" # ok"),
            s(&[("\"👩\u{200d}💻\"", Quoted), ("# ok", Comment)])
        );
    }

    #[test]
    fn empty_lines_and_plain_text_have_no_spans() {
        let lines = highlight_source("a.rs".into(), "\nlet\n".into());
        assert_eq!(lines.len(), 3);
        assert!(lines[0].spans.is_empty() && lines[2].spans.is_empty());
        assert!(
            highlight_source("a.txt".into(), "let x".into())[0]
                .spans
                .is_empty()
        );
    }

    #[test]
    fn palettes_are_the_swift_ones() {
        assert_eq!(syntax_palette(true).keyword, 0xFF7A73);
        assert_eq!(syntax_palette(false).string, 0x0A3069);
    }
}
