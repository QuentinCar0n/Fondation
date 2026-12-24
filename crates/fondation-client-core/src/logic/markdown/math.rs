//! TeX formulas as Unicode text (`MathText.swift`): `x^2 + \frac{a}{b}` reads "x² + a/b". No layout.
//! An unknown command keeps its name.

use unicode_segmentation::UnicodeSegmentation;

use super::math_tables::{SCRIPTS, double_struck, subscript, superscript, symbol, vulgar};
use crate::logic::swift::split_line_feed;
use crate::logic::swift_text::{count, is_number, trim, trim_lines};

/// Commands inside commands deeper than this are read as nothing: the text comes from an agent and
/// must not overflow the stack. Swift has no limit.
const MAX_DEPTH: u32 = 200;

/// The formula as Unicode text.
pub(crate) fn render(tex: &str) -> String {
    let mut parser = Parser {
        c: tex.graphemes(true).collect(),
        i: 0,
        depth: 0,
    };
    let out = parser.sequence(None);
    let lines: Vec<String> = split_line_feed(&out).map(collapse_spaces).collect();
    trim_lines(&lines.join("\n")).to_string()
}

fn collapse_spaces(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c != ' ' || !out.ends_with(' ') {
            out.push(c);
        }
    }
    out
}

/// Inline Markdown with its math spans (`$…$`, `\(…\)`) as italic Unicode text. Code spans are left
/// alone; a `$` that opens or closes on a space, or closes before a digit, is plain text.
pub(crate) fn inline_markdown(text: &str) -> String {
    if !text.contains('$') && !text.contains("\\(") {
        return text.to_string();
    }
    let c: Vec<&str> = text.graphemes(true).collect();
    let at = |i: usize| c.get(i).copied().unwrap_or("");
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    // No `\)` further on: the text is not read to its end for each `\(`.
    let mut unclosed = false;
    while i < c.len() {
        match c[i] {
            "`" => {
                // Copied as it is up to the same run of backticks.
                let n = c[i..].iter().take_while(|s| **s == "`").count();
                let fence = vec!["`"; n];
                let end = find(&fence, &c, i + n).map_or(i + n, |close| close + n);
                out.extend(c[i..end].iter().copied());
                i = end;
                continue;
            }
            "\\" if at(i + 1) == "$" => {
                out.push_str("\\$");
                i += 2;
                continue;
            }
            "\\" if at(i + 1) == "(" && !unclosed => {
                let close = find(&["\\", ")"], &c, i + 2);
                unclosed = close.is_none();
                if let Some(close) = close
                    && let Some(math) = emphasized(&c[i + 2..close])
                {
                    out.push_str(&math);
                    i = close + 2;
                    continue;
                }
            }
            "$" => {
                if let Some(close) = dollar_close(&c, i)
                    && let Some(math) = emphasized(&c[i + 1..close])
                {
                    out.push_str(&math);
                    i = close + 1;
                    continue;
                }
            }
            _ => {}
        }
        out.push_str(c[i]);
        i += 1;
    }
    out
}

fn first(s: &str) -> char {
    s.chars().next().unwrap_or('\0')
}

fn find(what: &[&str], c: &[&str], from: usize) -> Option<usize> {
    let rest = c.get(from..)?;
    rest.windows(what.len())
        .position(|w| w == what)
        .map(|at| from + at)
}

/// Closing `$` of the formula opened at `open`, at most 300 characters further.
fn dollar_close(c: &[&str], open: usize) -> Option<usize> {
    let start = open + 1;
    let white = |i: usize| first(c[i]).is_whitespace();
    if start >= c.len() || c[start] == "$" || white(start) || open > 0 && c[open - 1] == "$" {
        return None;
    }
    let mut j = start;
    while j < c.len() && j - start <= 300 {
        match c[j] {
            "\n" => return None,
            "\\" => j += 2,
            "$" => {
                let next = c.get(j + 1);
                let plain = white(j - 1) || next.is_some_and(|n| *n == "$" || is_number(first(n)));
                return (!plain).then_some(j);
            }
            _ => j += 1,
        }
    }
    None
}

/// Italic Markdown of a formula, its Markdown characters escaped; none when nothing is left of it.
fn emphasized(tex: &[&str]) -> Option<String> {
    let rendered = render(&tex.concat());
    if rendered.is_empty() {
        return None;
    }
    let mut out = String::from("*");
    for c in rendered.chars() {
        if "\\`*_[]<>#|~".contains(c) {
            out.push('\\');
        }
        out.push(if c == '\n' { ' ' } else { c });
    }
    out.push('*');
    Some(out)
}

struct Parser<'a> {
    c: Vec<&'a str>,
    i: usize,
    depth: u32,
}

impl<'a> Parser<'a> {
    fn peek(&self) -> Option<&'a str> {
        self.c.get(self.i).copied()
    }

    fn skip_spaces(&mut self) {
        while self.peek() == Some(" ") {
            self.i += 1;
        }
    }

    /// Text up to `stop` (consumed) or the end.
    fn sequence(&mut self, stop: Option<&str>) -> String {
        let mut out = String::new();
        self.depth += 1;
        while let Some(ch) = self.peek() {
            if Some(ch) == stop {
                self.i += 1;
                break;
            }
            if ch == "\\" {
                out.push_str(&self.command());
                continue;
            }
            self.i += 1;
            match ch {
                "{" if self.depth < MAX_DEPTH => out.push_str(&self.sequence(Some("}"))),
                "{" | "}" => {}
                "^" | "_" => {
                    let a = self.argument();
                    out.push_str(&script(&a, ch == "^"));
                }
                "&" | "~" | "\n" | "\t" | "\r" => out.push(' '),
                "-" => out.push('−'),
                "'" => out.push('′'),
                _ => out.push_str(ch),
            }
        }
        self.depth -= 1;
        out
    }

    /// One argument: a `{group}`, a command or a single character.
    fn argument(&mut self) -> String {
        self.skip_spaces();
        let Some(ch) = self.peek() else {
            return String::new();
        };
        if ch == "\\" {
            return self.command();
        }
        self.i += 1;
        match ch {
            "{" if self.depth < MAX_DEPTH => self.sequence(Some("}")),
            "{" => String::new(),
            "-" => "−".into(),
            _ => ch.into(),
        }
    }

    /// Raw text of a `{group}`, braces balanced.
    fn raw_argument(&mut self) -> String {
        self.skip_spaces();
        let Some(ch) = self.peek() else {
            return String::new();
        };
        self.i += 1;
        if ch != "{" {
            return ch.into();
        }
        let mut depth = 1;
        let mut out = String::new();
        while let Some(ch) = self.peek() {
            self.i += 1;
            match ch {
                "{" => depth += 1,
                "}" => {
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
                "\\" => {
                    if let Some(next @ ("{" | "}" | "$" | "%" | "&" | "#" | "_" | " ")) =
                        self.peek()
                    {
                        out.push_str(next);
                        self.i += 1;
                        continue;
                    }
                }
                _ => {}
            }
            out.push_str(ch);
        }
        out
    }

    fn optional_bracket(&mut self) -> Option<String> {
        if self.peek() != Some("[") {
            return None;
        }
        self.i += 1;
        let from = self.i;
        while self.peek().is_some_and(|c| c != "]") {
            self.i += 1;
        }
        let index = self.c[from..self.i].concat();
        self.i = (self.i + 1).min(self.c.len());
        Some(render(&index))
    }

    fn command(&mut self) -> String {
        self.i += 1;
        let Some(ch) = self.peek() else {
            return String::new();
        };
        if !first(ch).is_alphabetic() {
            self.i += 1;
            return match ch {
                "\\" => "\n",
                "," | ":" | ";" | " " | ">" => " ",
                "!" => "",
                "|" => "‖",
                _ => ch,
            }
            .into();
        }
        let from = self.i;
        while self.peek().is_some_and(|c| first(c).is_alphabetic()) {
            self.i += 1;
        }
        let name = self.c[from..self.i].concat();
        if self.depth >= MAX_DEPTH {
            return name;
        }
        self.depth += 1;
        let out = self.named(&name);
        self.depth -= 1;
        out
    }

    fn named(&mut self, name: &str) -> String {
        match name {
            "frac" | "dfrac" | "tfrac" | "cfrac" => {
                let (a, b) = (self.argument(), self.argument());
                fraction(&a, &b)
            }
            "binom" => {
                let (a, b) = (self.argument(), self.argument());
                format!("({a} choose {b})")
            }
            "sqrt" => {
                let index = self.optional_bracket().map(|i| script(&i, true));
                let a = self.argument();
                format!("{}√{}", index.unwrap_or_default(), wrap(&a))
            }
            "text" | "textrm" | "textit" | "textbf" | "textsf" | "texttt" | "mbox" => {
                self.raw_argument()
            }
            "operatorname" | "mathrm" | "mathit" | "mathbf" | "mathsf" | "mathtt"
            | "boldsymbol" | "bm" | "mathcal" | "mathscr" | "mathfrak" => self.argument(),
            "mathbb" => {
                let a = self.argument();
                a.graphemes(true)
                    .map(|c| double_struck(c).unwrap_or(c))
                    .collect()
            }
            "left" | "right" | "bigl" | "bigr" | "Bigl" | "Bigr" | "biggl" | "biggr" | "big"
            | "Big" | "bigg" | "Bigg" | "middle" => {
                if self.peek() == Some(".") {
                    self.i += 1;
                }
                String::new()
            }
            "displaystyle" | "textstyle" | "scriptstyle" | "limits" | "nolimits" | "nonumber"
            | "notag" => String::new(),
            "begin" => {
                self.raw_argument();
                // Columns of a matrix (`{array}{cc}`).
                if self.peek() == Some("{") {
                    self.raw_argument();
                }
                String::new()
            }
            "end" => {
                self.raw_argument();
                "\n".into()
            }
            "quad" => "  ".into(),
            "qquad" => "    ".into(),
            "not" => format!("{}\u{0338}", self.argument()),
            _ => match accent_mark(name) {
                Some(mark) => {
                    let a = self.argument();
                    a.graphemes(true).map(|c| format!("{c}{mark}")).collect()
                }
                None => symbol(name).unwrap_or(name).into(),
            },
        }
    }
}

fn accent_mark(name: &str) -> Option<char> {
    Some(match name {
        "hat" | "widehat" => '\u{0302}',
        "bar" | "overline" => '\u{0305}',
        "underline" => '\u{0332}',
        "vec" | "overrightarrow" => '\u{20D7}',
        "dot" => '\u{0307}',
        "ddot" => '\u{0308}',
        "tilde" | "widetilde" => '\u{0303}',
        _ => return None,
    })
}

fn fraction(a: &str, b: &str) -> String {
    if let Some(v) = vulgar(&format!("{a}/{b}")) {
        return v.into();
    }
    let digits = |s: &str| s.graphemes(true).all(|c| is_number(first(c)));
    if digits(a)
        && digits(b)
        && let Some(a) = convert(a, superscript)
        && let Some(b) = convert(b, subscript)
    {
        return format!("{a}⁄{b}");
    }
    format!("{}/{}", wrap(a), wrap(b))
}

/// `s` in parentheses unless it is one term.
fn wrap(s: &str) -> String {
    let t = trim(s);
    let simple = |c: &str| {
        let f = first(c);
        f.is_alphabetic() || is_number(f) || c == "." || count(c) == 1 && SCRIPTS.contains(c)
    };
    if count(t) <= 1 || t.starts_with('(') && t.ends_with(')') || t.graphemes(true).all(simple) {
        t.into()
    } else {
        format!("({t})")
    }
}

fn script(s: &str, sup: bool) -> String {
    let t = trim(s);
    match t {
        "" => return String::new(),
        "*" => return "∗".into(),
        "′" | "″" | "∗" | "†" | "‡" => return t.into(),
        _ => {}
    }
    if let Some(mapped) = convert(t, if sup { superscript } else { subscript }) {
        return mapped;
    }
    let mark = if sup { '^' } else { '_' };
    if count(t) == 1 {
        format!("{mark}{t}")
    } else {
        format!("{mark}({t})")
    }
}

/// Every character through the table, spaces dropped; none when one is missing.
fn convert(s: &str, table: fn(&str) -> Option<&'static str>) -> Option<String> {
    let chars = s.graphemes(true).filter(|c| *c != " ");
    let out: String = chars.map(table).collect::<Option<_>>()?;
    (!out.is_empty()).then_some(out)
}
