//! `when` clauses: `a && !(b || c)`. Empty is always true.

use std::collections::BTreeSet;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Expr {
    Ident(String),
    Not(Box<Expr>),
    And(Box<Expr>, Box<Expr>),
    Or(Box<Expr>, Box<Expr>),
}

impl Expr {
    /// Normal form: `(a && b) && !c`.
    fn text(&self) -> String {
        match self {
            Expr::Ident(n) => n.clone(),
            Expr::Not(e) => format!("!{}", e.wrapped()),
            Expr::And(l, r) => format!("{} && {}", l.wrapped(), r.wrapped()),
            Expr::Or(l, r) => format!("{} || {}", l.wrapped(), r.wrapped()),
        }
    }

    fn wrapped(&self) -> String {
        match self {
            Expr::Ident(_) | Expr::Not(_) => self.text(),
            _ => format!("({})", self.text()),
        }
    }

    fn eval(&self, flags: &[String]) -> bool {
        match self {
            Expr::Ident(n) => n == "true" || (n != "false" && flags.iter().any(|f| f == n)),
            Expr::Not(e) => !e.eval(flags),
            Expr::And(l, r) => l.eval(flags) && r.eval(flags),
            Expr::Or(l, r) => l.eval(flags) || r.eval(flags),
        }
    }

    fn names(&self, out: &mut BTreeSet<String>) {
        match self {
            Expr::Ident(n) => {
                out.insert(n.clone());
            }
            Expr::Not(e) => e.names(out),
            Expr::And(l, r) | Expr::Or(l, r) => {
                l.names(out);
                r.names(out);
            }
        }
    }
}

/// Deeper or longer than this is not a clause a person wrote; it bounds the recursion.
const MAX_DEPTH: usize = 64;
const MAX_TOKENS: usize = 512;

struct Parser {
    tokens: Vec<String>,
    at: usize,
}

impl Parser {
    fn peek(&self) -> Option<&str> {
        self.tokens.get(self.at).map(String::as_str)
    }

    fn primary(&mut self, depth: usize) -> Option<Expr> {
        if depth > MAX_DEPTH {
            return None;
        }
        let token = self.peek()?.to_string();
        match token.as_str() {
            "!" => {
                self.at += 1;
                Some(Expr::Not(Box::new(self.primary(depth + 1)?)))
            }
            "(" => {
                self.at += 1;
                let e = self.or(depth + 1)?;
                if self.peek() != Some(")") {
                    return None;
                }
                self.at += 1;
                Some(e)
            }
            ")" | "&&" | "||" => None,
            _ => {
                self.at += 1;
                Some(Expr::Ident(token))
            }
        }
    }

    fn and(&mut self, depth: usize) -> Option<Expr> {
        let mut l = self.primary(depth)?;
        while self.peek() == Some("&&") {
            self.at += 1;
            l = Expr::And(Box::new(l), Box::new(self.primary(depth)?));
        }
        Some(l)
    }

    fn or(&mut self, depth: usize) -> Option<Expr> {
        let mut l = self.and(depth)?;
        while self.peek() == Some("||") {
            self.at += 1;
            l = Expr::Or(Box::new(l), Box::new(self.and(depth)?));
        }
        Some(l)
    }
}

fn is_name(c: char) -> bool {
    c.is_alphanumeric() || matches!(c, '_' | '.' | '-')
}

/// The text is not a clause.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Invalid;

/// `Ok(None)`: an empty clause.
pub(super) fn parse(s: &str) -> Result<Option<Expr>, Invalid> {
    let mut tokens = vec![];
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            c if c.is_whitespace() => {}
            '(' | ')' | '!' => tokens.push(c.to_string()),
            '&' | '|' => {
                if chars.next() != Some(c) {
                    return Err(Invalid);
                }
                tokens.push(format!("{c}{c}"));
            }
            c if is_name(c) => {
                let mut name = c.to_string();
                while let Some(n) = chars.next_if(|n| is_name(*n)) {
                    name.push(n);
                }
                tokens.push(name);
            }
            _ => return Err(Invalid),
        }
    }
    if tokens.len() > MAX_TOKENS {
        return Err(Invalid);
    }
    if tokens.is_empty() {
        return Ok(None);
    }
    let mut p = Parser { tokens, at: 0 };
    match p.or(0) {
        Some(e) if p.at == p.tokens.len() => Ok(Some(e)),
        _ => Err(Invalid),
    }
}

/// A condition or a group of the visual editor of a clause.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WhenItem {
    pub negated: bool,
    /// The variable of a condition; empty for a group.
    pub name: String,
    pub is_group: bool,
    /// `and` or `or`, for a group.
    pub op: String,
    pub children: Vec<WhenItem>,
}

fn collect(e: &Expr, and: bool, out: &mut Vec<WhenItem>) {
    match e {
        Expr::And(l, r) if and => {
            collect(l, and, out);
            collect(r, and, out);
        }
        Expr::Or(l, r) if !and => {
            collect(l, and, out);
            collect(r, and, out);
        }
        _ => out.push(WhenItem::from(e)),
    }
}

impl From<&Expr> for WhenItem {
    fn from(e: &Expr) -> Self {
        match e {
            Expr::Ident(n) => WhenItem {
                negated: false,
                name: n.clone(),
                is_group: false,
                op: "and".into(),
                children: vec![],
            },
            Expr::Not(x) => {
                let mut item = WhenItem::from(x.as_ref());
                item.negated = !item.negated;
                item
            }
            Expr::And(..) | Expr::Or(..) => {
                let and = matches!(e, Expr::And(..));
                let mut children = vec![];
                collect(e, and, &mut children);
                WhenItem {
                    negated: false,
                    name: String::new(),
                    is_group: true,
                    op: if and { "and" } else { "or" }.into(),
                    children,
                }
            }
        }
    }
}

impl WhenItem {
    fn expr(&self) -> Option<Expr> {
        let e = if self.is_group {
            self.children
                .iter()
                .filter_map(WhenItem::expr)
                .reduce(|l, r| {
                    if self.op == "and" {
                        Expr::And(Box::new(l), Box::new(r))
                    } else {
                        Expr::Or(Box::new(l), Box::new(r))
                    }
                })?
        } else if self.name.is_empty() {
            return None;
        } else {
            Expr::Ident(self.name.clone())
        };
        Some(if self.negated {
            Expr::Not(Box::new(e))
        } else {
            e
        })
    }
}

/// A clause as the editor shows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WhenClause {
    pub valid: bool,
    /// The normal form; the text as typed when it is not a clause.
    pub text: String,
    /// `None` for an empty or an invalid clause.
    pub root: Option<WhenItem>,
}

#[uniffi::export]
pub fn when_parse(text: String) -> WhenClause {
    match parse(&text) {
        Ok(e) => WhenClause {
            valid: true,
            text: e.as_ref().map(Expr::text).unwrap_or_default(),
            root: e.as_ref().map(WhenItem::from),
        },
        Err(Invalid) => WhenClause {
            valid: false,
            text,
            root: None,
        },
    }
}

/// The text of an edited tree; empty when nothing is left of it.
#[uniffi::export]
pub fn when_text(root: Option<WhenItem>) -> String {
    root.and_then(|r| r.expr())
        .map(|e| e.text())
        .unwrap_or_default()
}

/// Whether a clause holds when only `flags` are true. A clause that cannot be read never holds.
#[uniffi::export]
pub fn when_is_true(clause: String, flags: Vec<String>) -> bool {
    holds(&clause, &flags)
}

pub(super) fn holds(clause: &str, flags: &[String]) -> bool {
    match parse(clause) {
        Ok(None) => true,
        Ok(Some(e)) => e.eval(flags),
        Err(Invalid) => false,
    }
}

pub(super) fn names(clause: &str) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    if let Ok(Some(e)) = parse(clause) {
        e.names(&mut out);
    }
    out
}

/// What two clauses are compared by: empty is `true`.
pub(super) fn normal(clause: &str) -> String {
    match parse(clause.trim()) {
        Ok(None) => "true".into(),
        Ok(Some(e)) => e.text(),
        Err(Invalid) => clause.trim().into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn on(clause: &str, flags: &[&str]) -> bool {
        let flags: Vec<String> = flags.iter().map(|f| f.to_string()).collect();
        holds(clause, &flags)
    }

    #[test]
    fn clauses_are_evaluated() {
        assert!(on("", &[]));
        assert!(on("!terminalFocus", &[]));
        assert!(!on("!terminalFocus", &["terminalFocus"]));
        assert!(on("a && b", &["a", "b"]));
        assert!(!on("a && b", &["a"]));
        // `&&` binds tighter than `||`.
        assert!(on("a || b && c", &["a"]));
        assert!(!on("(a || b) && c", &["a"]));
        assert!(on("true && !false", &[]));
        assert!(!on("isMac", &["isDesktop"]));
        assert!(!on("a &&", &["a"]));
    }

    #[test]
    fn the_text_is_normalized() {
        for (from, to) in [
            ("a&&b&&!c", "(a && b) && !c"),
            ("  ", ""),
            ("!(a||b)", "!(a || b)"),
            ("((a))", "a"),
        ] {
            let c = when_parse(from.into());
            assert!(c.valid);
            assert_eq!(c.text, to);
        }
        for bad in ["a &", "a b", "(a", "a)", "&& a", "a # b", "!"] {
            let c = when_parse(bad.into());
            assert!(!c.valid, "{bad}");
            assert_eq!(c.text, bad);
        }
        assert!(!when_parse("!".repeat(400) + "a").valid);
    }

    #[test]
    fn a_tree_flattens_one_operator_and_gives_its_text_back() {
        let c = when_parse("a && b && !(c || d)".into());
        let root = c.root.clone().unwrap();
        assert_eq!((root.is_group, root.op.as_str()), (true, "and"));
        assert_eq!(root.children.len(), 3);
        assert!(root.children[2].negated && root.children[2].is_group);
        assert_eq!(when_text(c.root), "(a && b) && !(c || d)");
        assert_eq!(when_text(None), "");
        // A group without a condition is nothing.
        let empty = WhenItem {
            children: vec![],
            ..root
        };
        assert_eq!(when_text(Some(empty)), "");
    }
}
