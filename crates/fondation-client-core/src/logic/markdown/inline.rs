//! Inline Markdown to text and styled runs, as Apple's `AttributedString(markdown:)` with
//! `inlineOnlyPreservingWhitespace` reads it: the inline half of cmark-gfm (emphasis, strikethrough,
//! code, links, images, autolinks, entities, HTML tags kept as text). Nothing here is a block.

use std::collections::HashMap;
use std::sync::LazyLock;

use super::punctuation::PUNCTUATION;

/// Style of a run of text. `link` and `image` are addresses.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Style {
    pub bold: bool,
    pub italic: bool,
    pub strike: bool,
    pub code: bool,
    pub link: Option<String>,
    pub image: Option<String>,
    /// Source of a model reference (`model:<instance>/<model>`).
    pub model: Option<String>,
}

/// A run with its style, in reading order. Runs that touch have different styles.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Run {
    pub text: String,
    pub style: Style,
}

/// A piece of the text while it is read. Delimiters are pieces too, until they pair.
struct Piece {
    text: String,
    code: bool,
    /// Address of an autolink.
    link: Option<String>,
}

/// A run of `*`, `_` or `~`.
struct Delimiter {
    piece: usize,
    ch: u8,
    /// Characters left.
    len: usize,
    /// Characters the run had (the rule of three looks at them).
    total: usize,
    can_open: bool,
    can_close: bool,
    active: bool,
}

struct Bracket {
    piece: usize,
    /// Place in the text after the bracket.
    after: usize,
    delimiters: usize,
    image: bool,
    active: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mark {
    Bold,
    Italic,
    Strike,
}

/// Pieces from the first to before the last carry the mark.
struct Span<T> {
    from: usize,
    to: usize,
    mark: T,
}

/// Nothing in this text needs a parser: most list items and paragraphs of a chat are plain.
fn is_plain(s: &str) -> bool {
    let special = |b: &u8| {
        matches!(
            b,
            b'*' | b'_' | b'~' | b'`' | b'[' | b']' | b'<' | b'\\' | b'&' | b':' | b'@'
        )
    };
    !s.as_bytes().iter().any(special) && !s.contains("www.")
}

pub(crate) fn parse(s: &str) -> Vec<Run> {
    if s.is_empty() {
        return Vec::new();
    }
    if is_plain(s) {
        return vec![Run {
            text: s.to_string(),
            style: Style::default(),
        }];
    }
    let mut parser = Parser {
        s,
        at: 0,
        pieces: Vec::new(),
        delimiters: Vec::new(),
        brackets: Vec::new(),
        marks: Vec::new(),
        links: Vec::new(),
        backticks: HashMap::new(),
        unclosed: Vec::new(),
    };
    parser.read();
    parser.pair_delimiters(0);
    parser.runs()
}

struct Parser<'a> {
    s: &'a str,
    at: usize,
    pieces: Vec<Piece>,
    delimiters: Vec<Delimiter>,
    brackets: Vec<Bracket>,
    marks: Vec<Span<Mark>>,
    /// Links and images (`true`) with their address.
    links: Vec<Span<(bool, String)>>,
    /// Length of a backtick run with no closing run, and from where it was looked for.
    backticks: HashMap<usize, usize>,
    /// Ends of HTML the text does not have any more, see `html_tag`.
    unclosed: Vec<&'static str>,
}

impl<'a> Parser<'a> {
    fn rest(&self) -> &'a str {
        &self.s[self.at..]
    }

    fn push(&mut self, text: &str) {
        // Plain text joins the plain piece before it, unless a delimiter or a bracket needs it.
        let n = self.pieces.len();
        let held = self.delimiters.last().is_some_and(|d| d.piece + 1 == n)
            || self.brackets.last().is_some_and(|b| b.piece + 1 == n)
            || self.links.last().is_some_and(|l| l.to == n)
            || self.marks.last().is_some_and(|m| m.to == n);
        match self.pieces.last_mut() {
            Some(p) if !held && !p.code && p.link.is_none() => p.text.push_str(text),
            _ => self.push_piece(text, false, None),
        }
    }

    fn push_piece(&mut self, text: &str, code: bool, link: Option<String>) {
        self.pieces.push(Piece {
            text: text.to_string(),
            code,
            link,
        });
    }

    fn read(&mut self) {
        while let Some(b) = self.rest().bytes().next() {
            match b {
                b'`' => self.backtick(),
                b'\\' => self.backslash(),
                b'&' => self.entity(),
                b'<' => self.angle(),
                b'*' | b'_' | b'~' => self.delimiter(b),
                b'[' => self.open_bracket(false),
                b'!' if self.rest().starts_with("![") => self.open_bracket(true),
                b']' => self.close_bracket(),
                b':' | b'w' | b'@' if self.autolink(b) => {}
                _ => {
                    let rest = self.rest();
                    let special = |c: char| {
                        matches!(
                            c,
                            '`' | '\\'
                                | '&'
                                | '<'
                                | '*'
                                | '_'
                                | '~'
                                | '['
                                | '!'
                                | ']'
                                | ':'
                                | 'w'
                                | '@'
                        )
                    };
                    let first = rest.chars().next().map_or(0, char::len_utf8);
                    let len = rest[first..]
                        .find(special)
                        .map_or(rest.len(), |n| first + n);
                    self.push(&rest[..len]);
                    self.at += len;
                }
            }
        }
    }

    fn take(&mut self, len: usize) {
        let text = &self.rest()[..len];
        self.push(text);
        self.at += len;
    }

    fn backtick(&mut self) {
        let rest = self.rest();
        let n = run_len(rest, b'`');
        let missing = self.backticks.get(&n).is_some_and(|from| self.at >= *from);
        let close = if missing {
            None
        } else {
            closing_backticks(rest, n)
        };
        let Some(close) = close else {
            self.backticks.entry(n).or_insert(self.at);
            self.take(n);
            return;
        };
        let code = rest[n..close]
            .replace("\r\n", " ")
            .replace(['\n', '\r'], " ");
        let spaced = code.len() > 2 && code.starts_with(' ') && code.ends_with(' ');
        let code = if spaced && !code.trim_matches(' ').is_empty() {
            &code[1..code.len() - 1]
        } else {
            &code
        };
        self.push_piece(code, true, None);
        self.at += close + n;
    }

    fn backslash(&mut self) {
        let next = self.rest().as_bytes().get(1);
        if next.is_some_and(u8::is_ascii_punctuation) {
            self.at += 1;
        }
        self.take(1);
    }

    fn entity(&mut self) {
        match entity(self.rest()) {
            Some((text, len)) => {
                self.push(&text);
                self.at += len;
            }
            None => self.take(1),
        }
    }

    /// `<https://…>`, `<a@b.c>` or an HTML tag, which stays as text.
    fn angle(&mut self) {
        let rest = self.rest();
        if let Some(end) = rest.find('>') {
            let inner = &rest[1..end];
            let url = if is_absolute_uri(inner) {
                Some(unescape(inner))
            } else if is_email(inner) {
                Some(format!("mailto:{}", unescape(inner)))
            } else {
                None
            };
            if let Some(url) = url {
                self.push_piece(&unescape(inner), false, Some(url));
                self.at += end + 1;
                return;
            }
        }
        match html_tag(rest, &mut self.unclosed) {
            Some(len) => {
                self.push_piece(&rest[..len], false, None);
                self.at += len;
            }
            None => self.take(1),
        }
    }

    fn delimiter(&mut self, ch: u8) {
        let rest = self.rest();
        let n = run_len(rest, ch);
        let before = self.s[..self.at].chars().next_back().unwrap_or('\n');
        let after = rest[n..].chars().next().unwrap_or('\n');
        let (space_before, space_after) = (before.is_whitespace(), after.is_whitespace());
        let (punct_before, punct_after) = (is_punctuation(before), is_punctuation(after));
        let left = !space_after && (!punct_after || space_before || punct_before);
        let right = !space_before && (!punct_before || space_after || punct_after);
        let (can_open, can_close) = match ch {
            b'_' => (
                left && (!right || punct_before),
                right && (!left || punct_after),
            ),
            _ => (left, right),
        };
        self.push_piece(&rest[..n], false, None);
        self.at += n;
        if (can_open || can_close) && (ch != b'~' || n <= 2) {
            self.delimiters.push(Delimiter {
                piece: self.pieces.len() - 1,
                ch,
                len: n,
                total: n,
                can_open,
                can_close,
                active: true,
            });
        }
    }

    fn open_bracket(&mut self, image: bool) {
        let text = if image { "![" } else { "[" };
        self.push_piece(text, false, None);
        self.at += text.len();
        self.brackets.push(Bracket {
            piece: self.pieces.len() - 1,
            after: self.at,
            delimiters: self.delimiters.len(),
            image,
            active: true,
        });
    }

    fn close_bracket(&mut self) {
        let Some(open) = self.brackets.pop() else {
            return self.take(1);
        };
        // No reference links: this mode has no definitions.
        let target = open
            .active
            .then(|| link_target(&self.rest()[1..]))
            .flatten();
        let Some((url, len)) = target else {
            return self.take(1);
        };
        debug_assert!(open.after <= self.at);
        self.at += 1 + len;
        self.pair_delimiters(open.delimiters);
        self.pieces[open.piece].text.clear();
        self.links.push(Span {
            from: open.piece,
            to: self.pieces.len(),
            mark: (open.image, url),
        });
        if !open.image {
            // No link inside a link.
            for b in self.brackets.iter_mut().filter(|b| !b.image) {
                b.active = false;
            }
        }
    }

    /// Bare addresses (the autolink extension): `https://…`, `www.…`, `a@b.c`. Not inside brackets.
    fn autolink(&mut self, b: u8) -> bool {
        if self.brackets.iter().any(|b| b.active) {
            return false;
        }
        let before = &self.s[..self.at];
        let rest = self.rest();
        let (back, len, prefix) = match b {
            b':' if rest.starts_with("://") => {
                let scheme = before.len()
                    - before
                        .trim_end_matches(|c: char| c.is_ascii_alphabetic())
                        .len();
                let name = &before[before.len() - scheme..];
                let safe = ["http", "https", "ftp"]
                    .iter()
                    .any(|s| name.eq_ignore_ascii_case(s));
                match bare_url(&rest[3..], true) {
                    Some(len) if safe => (scheme, 3 + len, ""),
                    _ => return false,
                }
            }
            b'w' if rest.starts_with("www.") => {
                let free = before
                    .chars()
                    .next_back()
                    .is_none_or(|c| c.is_ascii_whitespace() || matches!(c, '*' | '_' | '~' | '('));
                match bare_url(rest, false) {
                    Some(len) if free => (0, len, "http://"),
                    _ => return false,
                }
            }
            b'@' => {
                let is_name =
                    |c: char| c.is_ascii_alphanumeric() || matches!(c, '.' | '+' | '-' | '_');
                let name = before.len() - before.trim_end_matches(is_name).len();
                match email_domain(&rest[1..]) {
                    Some(len) if name > 0 => (name, 1 + len, "mailto:"),
                    _ => return false,
                }
            }
            _ => return false,
        };
        if !self.unread(back) {
            return false;
        }
        let text = &self.s[self.at - back..self.at + len];
        self.push_piece(text, false, Some(format!("{prefix}{text}")));
        self.at += len;
        true
    }

    /// Takes the last `len` bytes read back out of the pieces. Fails when they are not plain text
    /// (an escape, a delimiter): the address is then left as text.
    fn unread(&mut self, len: usize) -> bool {
        if len == 0 {
            return true;
        }
        let taken = &self.s[self.at - len..self.at];
        let mut from = self.pieces.len();
        let mut left = len;
        while left > 0 {
            let Some(p) = from.checked_sub(1).and_then(|i| self.pieces.get(i)) else {
                return false;
            };
            let n = p.text.len().min(left);
            let Some(tail) = p.text.get(p.text.len() - n..) else {
                return false;
            };
            if p.code || p.link.is_some() || n == 0 || !taken[..left].ends_with(tail) {
                return false;
            }
            left -= n;
            from -= 1;
        }
        // Underscores of a name were read as delimiters: they are not any more.
        let mut left = len;
        while left > 0 {
            let last = self.pieces.len() - 1;
            let n = self.pieces[last].text.len().min(left);
            let keep = self.pieces[last].text.len() - n;
            if self.delimiters.last().is_some_and(|d| d.piece == last) {
                self.delimiters.pop();
            }
            self.pieces[last].text.truncate(keep);
            if keep == 0 {
                self.pieces.pop();
            }
            left -= n;
        }
        true
    }

    /// `process_emphasis` of cmark for the delimiters from `bottom` on, which it then drops.
    fn pair_delimiters(&mut self, bottom: usize) {
        // Lowest opener worth looking at, by character, whether the closer opens too, and length.
        let mut floors: HashMap<(u8, bool, usize), usize> = HashMap::new();
        // Active delimiter before each one: closers skip what was already paired or dropped.
        let mut stack: Vec<usize> = Vec::new();
        for i in bottom..self.delimiters.len() {
            while self.delimiters[i].active && self.delimiters[i].can_close {
                let c = &self.delimiters[i];
                let key = (c.ch, c.can_open, c.total % 3);
                let floor = floors.get(&key).copied().unwrap_or(bottom);
                let fits = |o: usize| {
                    let d = &self.delimiters[o];
                    d.can_open
                        && d.ch == c.ch
                        && (!(c.can_open || d.can_close)
                            || c.total.is_multiple_of(3)
                            || !(d.total + c.total).is_multiple_of(3))
                };
                let found = stack
                    .iter()
                    .rposition(|o| *o < floor || fits(*o))
                    .filter(|p| stack[*p] >= floor);
                let Some(place) = found else {
                    floors.insert(key, i);
                    break;
                };
                let open = stack[place];
                stack.truncate(place + 1);
                self.pair(open, i);
                if !self.delimiters[open].active {
                    stack.pop();
                }
            }
            let d = &self.delimiters[i];
            if d.active && d.can_open {
                stack.push(i);
            }
        }
        self.delimiters.truncate(bottom);
    }

    fn pair(&mut self, open: usize, close: usize) {
        let (o, c) = (&self.delimiters[open], &self.delimiters[close]);
        let (from, to) = (o.piece, c.piece);
        let used = if o.ch == b'~' {
            if o.len != c.len {
                // `~a~~`: both stay as text.
                self.delimiters[open].active = false;
                self.delimiters[close].active = false;
                return;
            }
            o.len
        } else if o.len >= 2 && c.len >= 2 {
            2
        } else {
            1
        };
        let mark = match (o.ch, used) {
            (b'~', _) => Mark::Strike,
            (_, 2) => Mark::Bold,
            _ => Mark::Italic,
        };
        self.marks.push(Span {
            from: from + 1,
            to,
            mark,
        });
        for d in [open, close] {
            let d = &mut self.delimiters[d];
            d.len -= used;
            d.active = d.len > 0;
            self.pieces[d.piece].text.truncate(d.len);
        }
    }

    fn runs(self) -> Vec<Run> {
        let n = self.pieces.len();
        let mut depth = vec![[0_i32; 3]; n + 1];
        for m in &self.marks {
            depth[m.from][m.mark as usize] += 1;
            depth[m.to][m.mark as usize] -= 1;
        }
        let mut link: Vec<Option<&String>> = vec![None; n];
        let mut image: Vec<Option<&String>> = vec![None; n];
        // The innermost image of nested ones wins: they are closed first.
        for l in &self.links {
            let slots = if l.mark.0 { &mut image } else { &mut link };
            for slot in &mut slots[l.from..l.to] {
                slot.get_or_insert(&l.mark.1);
            }
        }
        let mut on = [0_i32; 3];
        let mut runs: Vec<Run> = Vec::new();
        for (i, p) in self.pieces.iter().enumerate() {
            for (on, d) in on.iter_mut().zip(depth[i]) {
                *on += d;
            }
            if p.text.is_empty() {
                continue;
            }
            let style = Style {
                bold: on[Mark::Bold as usize] > 0,
                italic: on[Mark::Italic as usize] > 0,
                strike: on[Mark::Strike as usize] > 0,
                code: p.code,
                // An empty address is no `URL`.
                link: p
                    .link
                    .as_ref()
                    .or(link[i])
                    .filter(|u| !u.is_empty())
                    .cloned(),
                image: image[i].filter(|u| !u.is_empty()).cloned(),
                model: None,
            };
            match runs.last_mut() {
                Some(last) if last.style == style => last.text.push_str(&p.text),
                _ => runs.push(Run {
                    text: p.text.clone(),
                    style,
                }),
            }
        }
        runs
    }
}

fn run_len(s: &str, b: u8) -> usize {
    s.bytes().take_while(|c| *c == b).count()
}

/// Start of the run of exactly `n` backticks that closes the one `s` starts with.
fn closing_backticks(s: &str, n: usize) -> Option<usize> {
    let mut at = n;
    loop {
        at += s[at..].find('`')?;
        let len = run_len(&s[at..], b'`');
        if len == n {
            return Some(at);
        }
        at += len;
    }
}

fn is_punctuation(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_punctuation();
    }
    let c = u32::from(c);
    let after = PUNCTUATION.partition_point(|(first, _)| *first <= c);
    after > 0 && c <= PUNCTUATION[after - 1].1
}

/// Named character references of HTML 5: name, then its code points.
static ENTITIES: LazyLock<HashMap<&'static str, String>> = LazyLock::new(|| {
    let line = |l: &'static str| {
        let (name, codes) = l.split_once(' ')?;
        let chars = codes
            .split(' ')
            .filter_map(|c| u32::from_str_radix(c, 16).ok());
        Some((name, chars.filter_map(char::from_u32).collect()))
    };
    include_str!("entities.txt")
        .lines()
        .filter_map(line)
        .collect()
});

/// The text of the reference `s` starts with, and its length.
fn entity(s: &str) -> Option<(String, usize)> {
    // The longest name has 31 letters.
    let end = s.bytes().take(40).position(|b| b == b';')?;
    let name = &s[1..end];
    let Some(number) = name.strip_prefix('#') else {
        return ENTITIES.get(name).map(|t| (t.clone(), end + 1));
    };
    let (digits, radix, max) = match number.strip_prefix(['x', 'X']) {
        Some(hex) => (hex, 16, 6),
        None => (number, 10, 7),
    };
    if digits.is_empty() || digits.len() > max || !digits.chars().all(|c| c.is_digit(radix)) {
        return None;
    }
    let code = u32::from_str_radix(digits, radix).ok()?;
    let c = char::from_u32(code).filter(|c| *c != '\0');
    Some((c.unwrap_or('\u{FFFD}').to_string(), end + 1))
}

/// References and backslash escapes read, as in the address of a link.
fn unescape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(at) = rest.find(['\\', '&']) {
        out.push_str(&rest[..at]);
        rest = &rest[at..];
        if let Some((text, len)) = rest.starts_with('&').then(|| entity(rest)).flatten() {
            out.push_str(&text);
            rest = &rest[len..];
            continue;
        }
        let next = rest.as_bytes().get(1);
        if rest.starts_with('\\') && next.is_some_and(u8::is_ascii_punctuation) {
            rest = &rest[1..];
        }
        out.push_str(&rest[..1]);
        rest = &rest[1..];
    }
    out.push_str(rest);
    out
}

fn is_absolute_uri(s: &str) -> bool {
    let Some((scheme, rest)) = s.split_once(':') else {
        return false;
    };
    let mut letters = scheme.bytes();
    (2..=32).contains(&scheme.len())
        && letters.next().is_some_and(|b| b.is_ascii_alphabetic())
        && letters.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-'))
        && !rest.bytes().any(|b| b <= b' ' || b == b'<')
}

fn is_email(s: &str) -> bool {
    let Some((name, domain)) = s.split_once('@') else {
        return false;
    };
    let is_name = |b: u8| b.is_ascii_alphanumeric() || b".!#$%&'*+/=?^_`{|}~-".contains(&b);
    let label = |l: &str| {
        (1..=63).contains(&l.len())
            && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            && !l.starts_with('-')
            && !l.ends_with('-')
    };
    !name.is_empty() && name.bytes().all(is_name) && domain.split('.').all(label)
}

/// Length of the HTML tag, comment, instruction, declaration or CDATA that `s` starts with.
/// `unclosed`: the ends the text does not have from here on, so that it is read once for each.
fn html_tag(s: &str, unclosed: &mut Vec<&'static str>) -> Option<usize> {
    let mut until = |start: usize, end: &'static str| {
        if unclosed.contains(&end) {
            return None;
        }
        let found = s.get(start..)?.find(end);
        if found.is_none() {
            unclosed.push(end);
        }
        found.map(|n| start + n + end.len())
    };
    if s.starts_with("<!--") {
        let short = ["<!-->", "<!--->"].iter().find(|t| s.starts_with(**t));
        return short.map(|t| t.len()).or_else(|| until(4, "-->"));
    }
    if s.starts_with("<?") {
        return until(2, "?>");
    }
    if s.starts_with("<![CDATA[") {
        return until(9, "]]>");
    }
    if let Some(name) = s.strip_prefix("<!") {
        return name
            .starts_with(|c: char| c.is_ascii_alphabetic())
            .then(|| until(2, ">"))
            .flatten();
    }
    let closing = s.starts_with("</");
    let body = &s[if closing { 2 } else { 1 }..];
    if !body.starts_with(|c: char| c.is_ascii_alphabetic()) {
        return None;
    }
    let is_tag = |c: char| c.is_ascii_alphanumeric() || c == '-';
    let mut rest = body.trim_start_matches(is_tag);
    let space = |s: &str| {
        s.len()
            - s.trim_start_matches(|c: char| c.is_ascii_whitespace())
                .len()
    };
    loop {
        let n = space(rest);
        let next = &rest[n..];
        if let Some(after) = next.strip_prefix('>') {
            return Some(s.len() - after.len());
        }
        if closing {
            return None;
        }
        if let Some(after) = next.strip_prefix("/>") {
            return Some(s.len() - after.len());
        }
        let is_first = |c: char| c.is_ascii_alphabetic() || matches!(c, '_' | ':');
        if n == 0 || !next.starts_with(is_first) {
            return None;
        }
        let is_name = |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | ':' | '-');
        rest = next.trim_start_matches(is_name);
        if let Some(value) = rest[space(rest)..].strip_prefix('=') {
            rest = attribute_value(&value[space(value)..])?;
        }
    }
}

/// What follows the value of an attribute.
fn attribute_value(s: &str) -> Option<&str> {
    for quote in ['"', '\''] {
        if let Some(inner) = s.strip_prefix(quote) {
            return inner.split_once(quote).map(|(_, after)| after);
        }
    }
    let end = s
        .find(|c: char| c.is_ascii_whitespace() || "\"'=<>`".contains(c))
        .unwrap_or(s.len());
    (end > 0).then(|| &s[end..])
}

/// `(address "title")` after a bracket: the address and the length. The title is dropped.
fn link_target(s: &str) -> Option<(String, usize)> {
    let body = s.strip_prefix('(')?;
    let start = body.trim_start_matches(|c: char| c.is_ascii_whitespace());
    let (url, rest) = match start.strip_prefix('<') {
        Some(inner) => {
            let end = unescaped(inner, |b| matches!(b, b'>' | b'<' | b'\n'))?;
            (&inner[..end], inner[end..].strip_prefix('>')?)
        }
        None => {
            let end = bare_target(start)?;
            start.split_at(end)
        }
    };
    let mut after = rest.trim_start_matches(|c: char| c.is_ascii_whitespace());
    if after.len() < rest.len() {
        let close = match after.bytes().next() {
            Some(q @ (b'"' | b'\'')) => Some(q),
            Some(b'(') => Some(b')'),
            _ => None,
        };
        if let Some(close) = close {
            let end = 1 + unescaped(&after[1..], |b| b == close)?;
            after = after[end + 1..].trim_start_matches(|c: char| c.is_ascii_whitespace());
        }
    }
    let after = after.strip_prefix(')')?;
    Some((unescape(url), s.len() - after.len()))
}

/// Place of the first byte that ends something and is not escaped.
fn unescaped(s: &str, ends: impl Fn(u8) -> bool) -> Option<usize> {
    let mut escaped = false;
    for (i, b) in s.bytes().enumerate() {
        if escaped {
            escaped = false;
        } else if b == b'\\' {
            escaped = true;
        } else if ends(b) {
            return Some(i);
        }
    }
    None
}

/// Length of an address without `<>`: no space, parentheses balanced (32 deep at most).
fn bare_target(s: &str) -> Option<usize> {
    let mut depth = 0;
    let mut escaped = false;
    for (i, b) in s.bytes().enumerate() {
        match b {
            _ if escaped && b.is_ascii_punctuation() => {}
            b'\\' => {
                escaped = true;
                continue;
            }
            b'(' => {
                depth += 1;
                if depth > 32 {
                    return None;
                }
            }
            b')' if depth == 0 => return Some(i),
            b')' => depth -= 1,
            b if b.is_ascii_whitespace() => return (depth == 0 && i > 0).then_some(i),
            b if b.is_ascii_control() => return None,
            _ => {}
        }
        escaped = false;
    }
    None
}

/// Length of the bare address `s` starts with, its domain first. `short`: one label is enough.
fn bare_url(s: &str, short: bool) -> Option<usize> {
    let is_host = |c: char| {
        c.is_alphanumeric()
            || matches!(c, '-' | '_' | '.')
            || !c.is_ascii() && !is_punctuation(c) && !c.is_whitespace()
    };
    let host = &s[..s.len() - s.trim_start_matches(is_host).len()];
    let no_underscore = host.rsplit('.').take(2).all(|l| !l.contains('_'));
    if !host.starts_with(char::is_alphanumeric) || !no_underscore || !short && !host.contains('.') {
        return None;
    }
    let end = s
        .find(|c: char| c.is_whitespace() || c == '<')
        .unwrap_or(s.len());
    let len = trimmed_url(&s[..end]);
    (len > 0).then_some(len)
}

/// `autolink_delim`: punctuation, an unbalanced `)` or an entity at the end is not the address's.
fn trimmed_url(s: &str) -> usize {
    let mut url = s;
    let opened = s.bytes().filter(|b| *b == b'(').count();
    let mut closed = s.bytes().filter(|b| *b == b')').count();
    while let Some(last) = url.bytes().last() {
        match last {
            b'?' | b'!' | b'.' | b',' | b':' | b'*' | b'_' | b'~' | b'\'' | b'"' => {
                url = &url[..url.len() - 1];
            }
            b')' if closed > opened => {
                closed -= 1;
                url = &url[..url.len() - 1];
            }
            b';' => {
                let name =
                    url[..url.len() - 1].trim_end_matches(|c: char| c.is_ascii_alphanumeric());
                let has_name = name.len() < url.len() - 1;
                url = if has_name && name.ends_with('&') {
                    &name[..name.len() - 1]
                } else {
                    &url[..url.len() - 1]
                };
            }
            _ => break,
        }
    }
    url.len()
}

/// Length of the domain of a bare e-mail address: a dot inside, a letter or digit at the end.
fn email_domain(s: &str) -> Option<usize> {
    let is_domain = |c: char| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_');
    let domain = &s[..s.len() - s.trim_start_matches(is_domain).len()];
    let domain = domain.trim_end_matches('.');
    let ends_well = domain.ends_with(|c: char| c.is_ascii_alphanumeric());
    (ends_well && domain.contains('.') && !domain.starts_with('.')).then_some(domain.len())
}
