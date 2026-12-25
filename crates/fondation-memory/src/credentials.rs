//! Finds a password, a key or a code written in a plain sentence, in English and in French:
//! "The staging password is Sunflower!2026.", "demo@example.com / Sunflower!2026".
//!
//! A sentence that only talks about passwords must pass ("The login page asks for a password."),
//! so a word that announces a secret is never enough: something that looks like its value has to
//! follow it, or stand close to it. A password made of one ordinary word is seen only right
//! after "is" ("the password is sunflower"); several ordinary words without quotes are not.

use std::sync::OnceLock;

use regex::Regex;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    /// What follows "is" may be an ordinary word.
    Password,
    /// A few digits.
    Code,
    Key,
}

macro_rules! re {
    ($name:ident, $pattern:expr) => {
        fn $name() -> &'static Regex {
            static RE: OnceLock<Regex> = OnceLock::new();
            RE.get_or_init(|| Regex::new($pattern).expect(stringify!($name)))
        }
    };
}

re!(
    announces,
    concat!(
        r"(?i)(?P<password>passwords?|passwd|pwd|passcodes?|pass ?phrases?|mots? de passe|mdp|phrases? secr[èe]tes?)",
        r"|(?P<code>pin code|code pin|(?:access|door|entry|alarm) codes?|codes? d['’]acc[èe]s|(?-i:PIN))",
        r"|(?P<key>api[ _-]?keys?|(?:access|secret|private)[ _-]?keys?|cl[ée]s? (?:d['’]\s?)?api|cl[ée]s? secr[èe]tes?",
        r"|credentials?|identifiants?|secrets?|tokens?|jetons?)"
    )
);
re!(
    account,
    r"(?i)\b(accounts?|log ?in|sign ?in|user ?names?|users?|credentials?|comptes?|identifiants?|connexion|se connecter)\b"
);
re!(clause_end, r"[.!?;]+\s+");
re!(
    email,
    r"(?i)^[a-z0-9._%+-]+@[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}"
);
// What has digits or symbols without being a secret: paths, files, versions, dates, durations,
// placeholders, variables, references and identifiers of this app.
re!(
    known_shape,
    concat!(
        r"(?i)^(?:",
        r"(?-i:\$[A-Z_{(]).*|[<{\[].*|.*(?:\*\*\*|•••|xxx|://).*",
        r"|~.*|\.{0,2}/.*|@[\w-]+/.*",
        r"|[\w.\-/@+]+\.(?:rs|swift|tsx?|jsx?|json|md|toml|ya?ml|py|go|sh|env|txt|html|css|log|sqlite|plist|pem|key|db|com|dev|io|net|org|fr|app|local|internal|example)(?::\d+(?:-\d+)?)?",
        r"|v?\d+(?:\.\d+)+\S*|v\d+\S*|\S+@v?\d\S*|\S+#\d+|#[0-9a-f]{3,8}",
        r"|\d{4}-\d{2}(?:-\d{2})?|\d{1,2}[:h]\d{2}",
        r"|\d{1,6}-?(?:s|ms|min|mins|h|hrs?|d|k|kb|mb|gb|secs?|seconds?|minutes?|hours?|days?|weeks?|months?|years?|chars?|characters?|bits?|bytes?|digits?|words?|steps?|factors?|fa|heures?|jours?|mois|ans?|caract[èe]res?|chiffres?)",
        r"|(?-i:[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+)|[a-z]+(?:_[a-z]+)+\d{0,2}",
        r"|(?:mem|thr|prj|itm|run|req|bot)_\w+",
        r")$"
    )
);
// Algorithms, products and standards whose names have digits.
re!(
    known_name,
    concat!(
        r"(?i)^(?:argon2(?:id?|d)?|pbkdf2|sha\d+|md5|base\d+|oauth\d?|saml\d?|(?:rs|es|hs|ps)\d{3}|aes\d*|ed25519|x25519",
        r"|x509|pkcs\d+|utf\d+|1password|ipv[46]|k8s|s3|ec2|i18n|l10n|a11y|e2e|x86|x64|arm64|h26[45]|mp[34]|web3|http[23]",
        r"|(?:iphone|ipad|ios|ipados|macos|watchos|android|windows|node|python|swift|rust|postgres|gpt|opus|sonnet|haiku|gemini|onepass)\d*[a-z]{0,3})$"
    )
);
re!(uuid, r"(?i)^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$");

const SYMBOLS: &[char] = &['!', '@', '#', '$', '%', '^', '&', '*', '?'];
const QUOTES: &[char] = &['"', '\'', '`', '“', '”', '«', '»', '‘', '’'];
/// Between the announcing word and its value.
const LINKS: &[&str] = &[
    "is", "are", "was", "were", "remains", "becomes", "equals", "est", "sont", "était", "vaut",
    "reste", "devient", "=", ":", "->", "=>", "→",
];
const CHANGES: &[&str] = &[
    "set", "changed", "reset", "updated", "switched", "changé", "passé", "mis",
];
const ADVERBS: &[&str] = &[
    "now",
    "still",
    "currently",
    "always",
    "just",
    "also",
    "maintenant",
    "toujours",
    "encore",
    "actuellement",
    "désormais",
];
/// What may follow the announcing word before "is": "the password for staging is". Another word
/// names something else: "the password reset is", "the token limit is".
const OPENERS: &[&str] = &[
    "for",
    "of",
    "to",
    "on",
    "in",
    "at",
    "from",
    "we",
    "i",
    "you",
    "that",
    "which",
    "used",
    "pour",
    "de",
    "du",
    "des",
    "sur",
    "à",
    "au",
    "aux",
    "dans",
    "que",
    "qui",
    "wifi",
    "wi-fi",
    "admin",
    "root",
    "staging",
    "prod",
    "production",
    "test",
    "demo",
    "démo",
];
/// Said of a password without being one.
const ORDINARY: &[&str] = &[
    "about",
    "absent",
    "blank",
    "compulsory",
    "confidential",
    "correct",
    "default",
    "different",
    "dynamic",
    "empty",
    "enough",
    "faible",
    "false",
    "fausse",
    "faux",
    "fort",
    "gone",
    "hidden",
    "identique",
    "incorrect",
    "invalid",
    "known",
    "local",
    "masked",
    "missing",
    "needed",
    "none",
    "null",
    "optional",
    "personal",
    "personnel",
    "private",
    "privé",
    "public",
    "quoi",
    "random",
    "ready",
    "right",
    "safe",
    "same",
    "secret",
    "secure",
    "short",
    "static",
    "strong",
    "there",
    "true",
    "unique",
    "unknown",
    "unsafe",
    "valid",
    "vide",
    "visible",
    "weak",
    "wrong",
    "written",
    "inconnu",
    "manquant",
    "correcte",
    "incorrecte",
    "valide",
    "invalide",
    "privée",
];
const ORDINARY_ENDINGS: &[&str] = &[
    "ed", "ing", "ly", "able", "ible", "ory", "ary", "less", "oire", "aire", "é", "ée", "és",
    "ées", "nel", "nelle", "ique",
];

/// A word without the punctuation and the marks around it.
fn bare(word: &str) -> &str {
    word.trim_matches(|c: char| {
        QUOTES.contains(&c) || matches!(c, '(' | ')' | ',' | ';' | '.' | ':' | '*' | '_')
    })
    .trim_end_matches(['!', '?', '.', ','])
}

/// Changes between letters and digits, separators left out: many in a generated key.
fn switches(word: &str) -> usize {
    let kinds: Vec<bool> = word
        .chars()
        .filter(|c| c.is_alphanumeric())
        .map(|c| c.is_ascii_digit())
        .collect();
    kinds.windows(2).filter(|w| w[0] != w[1]).count()
}

fn known(word: &str) -> bool {
    if known_shape().is_match(word) || email().find(word).is_some_and(|m| m.end() == word.len()) {
        return true;
    }
    // A path, unless it carries what only a password has.
    if word.contains('/') && !word.contains(SYMBOLS) {
        return true;
    }
    if word.contains(SYMBOLS) {
        return false;
    }
    // "SHA-256" and "gpt-4o" are one name in two parts, "opus-4-5" ends with a version.
    let (mut last, mut last_known, mut digits) = ("", false, false);
    for part in word.split(|c: char| !c.is_alphanumeric()) {
        if part.contains(|c: char| c.is_ascii_digit()) {
            digits = true;
            let version = last_known && part.len() <= 2;
            if !version
                && !known_name().is_match(part)
                && !known_name().is_match(&format!("{last}{part}"))
            {
                return false;
            }
            last_known = true;
        }
        last = part;
    }
    digits
}

/// Could be a secret where one is expected: letters with digits or symbols.
fn plausible(word: &str) -> bool {
    word.chars().count() >= 6
        && word.chars().any(char::is_alphabetic)
        && (word.chars().any(|c| c.is_ascii_digit()) || word.contains(SYMBOLS))
        && !known(word)
}

/// Looks like a secret in any sentence that names one.
fn striking(word: &str) -> bool {
    if !plausible(word)
        || uuid().is_match(word)
        || word.contains(['(', ')', '[', ']', '{', '}', '<', '>', '|', '\\'])
    {
        return false;
    }
    let n = word.chars().count();
    let digits = word.chars().any(|c| c.is_ascii_digit());
    (n >= 8 && digits && word.contains(SYMBOLS)) || (n >= 12 && switches(word) >= 4)
}

/// A hash named as such: "in commit 3f2a9c1d".
fn after_revision(words: &[&str], i: usize) -> bool {
    i > 0
        && matches!(
            bare(words[i - 1]).to_lowercase().as_str(),
            "commit" | "commits" | "revision" | "sha" | "hash" | "digest" | "checksum"
        )
}

fn ordinary(word: &str) -> bool {
    let w = word.to_lowercase();
    ORDINARY.contains(&w.as_str()) || ORDINARY_ENDINGS.iter().any(|e| w.ends_with(e))
}

/// Where the value of the announced secret starts in the words after it.
fn value_at(after: &[&str], kind: Kind) -> Option<usize> {
    let lower: Vec<String> = after.iter().take(10).map(|w| w.to_lowercase()).collect();
    let mut i = 0;
    loop {
        let w = lower.get(i)?.trim_matches(['(', ')', ',']);
        let changed = i > 0 && CHANGES.contains(&lower[i - 1].as_str());
        let colon = w.ends_with(':') && (i < 4 && kind != Kind::Key || i == 0);
        if LINKS.contains(&w) || colon || (changed && matches!(w, "to" | "en" | "à")) {
            break;
        }
        // The first word says whether this is still about the secret itself.
        let named = OPENERS.contains(&w) || CHANGES.contains(&w) || after[0].starts_with('(');
        let colon_ahead = kind != Kind::Key && lower.iter().take(4).any(|w| w.ends_with(':'));
        if i == 0 && !named && !colon_ahead {
            return None;
        }
        i += 1;
    }
    i += 1;
    while lower.get(i).is_some_and(|w| ADVERBS.contains(&w.as_str())) {
        i += 1;
    }
    if lower.get(i).is_some_and(|w| CHANGES.contains(&w.as_str()))
        && lower
            .get(i + 1)
            .is_some_and(|w| matches!(w.as_str(), "to" | "en" | "à"))
    {
        i += 2;
    }
    (i < after.len()).then_some(i)
}

/// What stands where the value is expected is one.
fn is_value(words: &[&str], i: usize, kind: Kind, plural: bool) -> bool {
    let raw = words[i];
    let word = bare(raw);
    if plausible(word) {
        return true;
    }
    if kind == Kind::Key {
        return false;
    }
    if (4..=12).contains(&word.len()) && word.chars().all(|c| c.is_ascii_digit()) {
        let unit = words.get(i + 1).map(|w| bare(w).to_lowercase());
        return !unit.is_some_and(|u| {
            [
                "char", "caract", "digit", "chiffre", "bit", "byte", "second",
            ]
            .iter()
            .any(|p| u.starts_with(p))
        });
    }
    if kind != Kind::Password || plural {
        return false;
    }
    if raw.starts_with(QUOTES) {
        let rest = words[i..].join(" ");
        let inside = rest.trim_start_matches(QUOTES);
        let quoted = inside.split(QUOTES).next().unwrap_or("").trim();
        return quoted.chars().count() >= 4 && !ordinary(quoted) && !known(quoted);
    }
    let n = word.chars().count();
    if n < 5 || !word.chars().all(char::is_alphabetic) || ordinary(word) {
        return false;
    }
    if n < 8 && word.chars().all(char::is_uppercase) {
        return false;
    }
    let last = i + 1 == words.len() || raw.ends_with(',');
    let capital = word.chars().next().is_some_and(char::is_uppercase);
    last || (capital
        && matches!(
            words[i + 1].to_lowercase().as_str(),
            "on" | "for" | "in" | "and" | "sur" | "pour" | "dans" | "et"
        ))
}

/// A letter, a digit or a joiner touches the match: part of another word (`password_hash`,
/// `secrets/mod.rs`, `1Password`). A prefix joined by `_` or `-` stays (`DB_PASSWORD is`).
fn whole_word(text: &str, start: usize, end: usize) -> bool {
    let before = text[..start].chars().next_back();
    let mut after = text[end..].chars();
    let next = after.next();
    !before.is_some_and(|c| c.is_alphanumeric() || matches!(c, '/' | '.'))
        && !next.is_some_and(|c| c.is_alphanumeric() || matches!(c, '_' | '/' | '-'))
        && !(next == Some('.') && after.next().is_some_and(char::is_alphanumeric))
}

fn announced(clause: &str) -> bool {
    for c in announces().captures_iter(clause) {
        let m = c.get(0).expect("whole match");
        if !whole_word(clause, m.start(), m.end()) {
            continue;
        }
        let kind = if c.name("password").is_some() {
            Kind::Password
        } else if c.name("code").is_some() {
            Kind::Code
        } else {
            Kind::Key
        };
        let plural = m.as_str().to_lowercase().starts_with("mots") || m.as_str().ends_with('s');
        // "password:Sunflower" and "password (staging)" are two words.
        let after = clause[m.end()..].replacen(':', ": ", 1);
        let after: Vec<&str> = after.split_whitespace().collect();
        let before: Vec<&str> = clause[..m.start()].split_whitespace().collect();
        if let Some(i) = value_at(&after, kind)
            && is_value(&after, i, kind, plural)
        {
            return true;
        }
        if let Some(first) = after.first().map(|w| bare(w)) {
            let digits =
                (4..=8).contains(&first.len()) && first.chars().all(|c| c.is_ascii_digit());
            if (kind == Kind::Password && plausible(first)) || (kind == Kind::Code && digits) {
                return true;
            }
        }
        let near = |words: &[&str], from: usize, to: usize| {
            (from..to.min(words.len()))
                .any(|i| striking(bare(words[i])) && !after_revision(words, i))
        };
        if near(&after, 0, 9) || near(&before, before.len().saturating_sub(7), before.len()) {
            return true;
        }
        // "Sunflower2026 is the staging password".
        let ends = after
            .first()
            .is_none_or(|w| OPENERS.contains(&w.to_lowercase().as_str()));
        if kind == Kind::Password && ends {
            let from = before.len().saturating_sub(5);
            for i in from..before.len() {
                let link = before[i].to_lowercase();
                if i > 0
                    && matches!(link.as_str(), "is" | "est" | "as" | "comme")
                    && plausible(bare(before[i - 1]))
                {
                    return true;
                }
            }
        }
    }
    false
}

/// A name and its password side by side.
fn paired(clause: &str) -> bool {
    let words: Vec<&str> = clause.split_whitespace().collect();
    let about_account = account().is_match(clause);
    for (i, raw) in words.iter().enumerate() {
        let word = raw.trim_matches(|c: char| QUOTES.contains(&c) || matches!(c, '(' | ')' | ','));
        let mail = email().find(word).map(|m| m.end());
        if let Some(end) = mail
            && let Some(rest) = word[end..].strip_prefix([':', '/', '|'])
            && plausible(bare(rest))
        {
            return true;
        }
        if about_account
            && !word.contains('/')
            && let Some((name, rest)) = word.split_once(':')
            && name.chars().count() >= 2
            && plausible(bare(rest))
        {
            return true;
        }
        let (Some(link), Some(value)) = (words.get(i + 1), words.get(i + 2)) else {
            continue;
        };
        let value = bare(value);
        let side = matches!(*link, "/" | "|" | ":" | "-" | "–");
        if side && (mail.is_some() || (about_account && *link != "-")) && plausible(value) {
            return true;
        }
        if mail.is_some() && (striking(value) || striking(bare(link))) {
            return true;
        }
    }
    false
}

/// The text gives a password, a key or a code.
pub(crate) fn in_text(text: &str) -> bool {
    clause_end()
        .split(text)
        .any(|clause| announced(clause) || paired(clause))
}

/// A short text whose subject says what it is: "staging password", "Sunflower"; "test account",
/// "demo / Sunflower2026".
pub(crate) fn under_subject(subject: &str, text: &str) -> bool {
    let words = text.split_whitespace().count();
    let subject = subject.trim_end_matches([':', '.', ' ']);
    (words <= 2 && in_text(&format!("{subject} is {}", text.trim())))
        || (words <= 4 && account().is_match(subject) && paired(&format!("{subject} {text}")))
}
