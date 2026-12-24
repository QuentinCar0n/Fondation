//! The words of a dictation (`TranscriptText.swift`, `DictationTimestamps.swift`).

use std::collections::BTreeMap;

use regex::{Regex, escape};

use super::settings::DictationLanguage;
use crate::logic::swift;
use crate::logic::swift_text::{is_newline, is_space};

/// A word heard live, with its place in the dictation, in seconds. Shown at once, and the text
/// that is left when the chosen engine fails.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DictationWord {
    pub text: String,
    pub start: f64,
    pub end: f64,
}

/// Words of a live text without times: spread evenly from `start` to `end`.
#[uniffi::export]
pub fn dictation_words(text: String, start: f64, end: f64) -> Vec<DictationWord> {
    let words: Vec<_> = text.split_whitespace().collect();
    let step = (end - start).max(0.0) / words.len().max(1) as f64;
    words
        .iter()
        .enumerate()
        .map(|(i, w)| DictationWord {
            text: (*w).into(),
            start: start + step * i as f64,
            end: start + step * (i + 1) as f64,
        })
        .collect()
}

/// The words that start in `[from, to)`.
pub(super) fn words(words: &[DictationWord], from: f64, to: f64) -> String {
    join(
        words
            .iter()
            .filter(|w| w.start >= from - 0.05 && w.start < to - 0.05)
            .map(|w| &w.text),
    )
}

/// One space between the parts, none before a punctuation.
pub(super) fn join(parts: impl IntoIterator<Item = impl AsRef<str>>) -> String {
    let mut out = String::new();
    for p in parts {
        let p = swift::trim(p.as_ref());
        if p.is_empty() {
            continue;
        }
        let glued =
            p.starts_with([',', '.', ';', ':', '!', '?', ')', '…']) && !p.starts_with("...");
        if !out.is_empty() && !glued {
            out.push(' ');
        }
        out += p;
    }
    out
}

const ENGLISH: [&str; 11] = [
    "um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "hmm", "hm", "mmm",
];
const FRENCH: [&str; 9] = [
    "euh", "euhh", "heu", "hum", "hmm", "hm", "bah euh", "ben euh", "mmm",
];

fn replace(text: &str, pattern: &str, with: &str) -> String {
    let re = Regex::new(pattern).expect("a constant pattern");
    re.replace_all(text, with).into_owned()
}

/// "Euh, je pense que, euh, c'est bon." as "Je pense que, c'est bon."
pub(super) fn remove_fillers(text: &str, language: DictationLanguage) -> String {
    let mut fillers: Vec<&str> = match language {
        DictationLanguage::Auto => [&ENGLISH[..], &FRENCH[..]].concat(),
        DictationLanguage::En => ENGLISH.into(),
        DictationLanguage::Fr => FRENCH.into(),
    };
    fillers.sort_by_key(|f| std::cmp::Reverse(f.len()));
    let mut out = text.to_string();
    for f in fillers {
        out = remove_filler(&out, f);
    }
    out = replace(&out, r"\s{2,}", " ");
    out = replace(&out, r"\s+([,.!?])", "$1");
    out = replace(&out, r"^[,\s]+", "");
    out = replace(&out, r",\s*([,.!?])", "$1");
    capitalized(swift::trim_spaces(&out))
}

fn remove_filler(text: &str, filler: &str) -> String {
    let re = Regex::new(&format!(r"(?i)(^|[\s,]){}", escape(filler))).expect("escaped");
    let mut out = String::new();
    let (mut kept, mut from) = (0, 0);
    while let Some(m) = re.captures_at(text, from) {
        let (all, before) = (m.get(0).expect("whole"), m.get(1).expect("group"));
        match filler_end(&text[all.end()..]) {
            Some(tail) => {
                out += &text[kept..before.end()];
                kept = all.end() + tail;
                from = kept;
            }
            // Inside a word: look again after its first character.
            None => {
                let next = text[all.start()..].chars().next().map_or(1, char::len_utf8);
                from = all.start() + next;
            }
        }
        if from > text.len() {
            break;
        }
    }
    out + &text[kept..]
}

/// Length of the points and commas that go with a filler. `None`: the word goes on.
fn filler_end(rest: &str) -> Option<usize> {
    let run = rest.trim_start_matches([',', '.', '…']);
    let mut end = rest.len() - run.len();
    loop {
        match rest[end..].chars().next() {
            None => return Some(end),
            Some(c) if c.is_whitespace() || ",.!?".contains(c) => return Some(end),
            Some(_) => end -= rest[..end].chars().next_back()?.len_utf8(),
        }
    }
}

/// Terms as they are written: "swift ui" as "SwiftUI", "x code" as "Xcode".
pub(super) fn apply_vocabulary(text: &str, vocabulary: &[String]) -> String {
    let mut out = text.to_string();
    for term in vocabulary.iter().filter(|t| swift::count(t) >= 2) {
        let letters: Vec<String> = term
            .chars()
            .filter(|c| *c != ' ')
            .map(|c| escape(&c.to_string()))
            .collect();
        if letters.len() < 2 {
            continue;
        }
        let Ok(re) = Regex::new(&format!("(?i){}", letters.join(r"[\s-]?"))) else {
            continue;
        };
        // Of a term in lower case only the cut forms are changed: "Cargo test" stays.
        let lower = *term == term.to_lowercase();
        let in_word = |c: Option<char>| c.is_some_and(char::is_alphanumeric);
        let mut next = String::new();
        let (mut kept, mut from) = (0, 0);
        while let Some(m) = re.find_at(&out, from) {
            if in_word(out[..m.start()].chars().next_back())
                || in_word(out[m.end()..].chars().next())
            {
                from = m.start() + out[m.start()..].chars().next().map_or(1, char::len_utf8);
                continue;
            }
            next += &out[kept..m.start()];
            let found = m.as_str();
            next += if lower && !found.contains([' ', '-']) {
                found
            } else {
                term
            };
            (kept, from) = (m.end(), m.end());
        }
        out = next + &out[kept..];
    }
    out
}

/// Whisper writes these on silence or noise: subtitles of the videos it learned from.
const MADE_UP: [&str; 13] = [
    "sous-titres réalisés par la communauté d'amara.org",
    "sous-titrage st' 501",
    "merci d'avoir regardé",
    "merci d'avoir regardé cette vidéo",
    "thanks for watching",
    "thank you for watching",
    "thank you",
    "sous-titrage société radio-canada",
    "[musique]",
    "[music]",
    "(musique)",
    "[blank_audio]",
    "[silence]",
];

fn is_made_up(text: &str) -> bool {
    let t = swift::trim(text).to_lowercase().replace('’', "'");
    let t = t.trim_matches(['.', '!', '?', ' ']);
    t.is_empty() || MADE_UP.contains(&t) || t.starts_with("sous-titres") && t.contains("amara")
}

fn capitalized(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        Some(c) if c.is_lowercase() => c.to_uppercase().chain(chars).collect(),
        _ => s.into(),
    }
}

/// How a text is cleaned.
#[derive(Debug, Clone)]
pub(super) struct Finish {
    pub language: DictationLanguage,
    pub vocabulary: Vec<String>,
    pub remove_fillers: bool,
}

impl Finish {
    pub fn text(&self, text: &str) -> String {
        let t = swift::trim(text);
        if is_made_up(t) {
            return String::new();
        }
        let mut t = apply_vocabulary(t, &self.vocabulary);
        if self.remove_fillers {
            t = remove_fillers(&t, self.language);
        }
        capitalized(&t)
    }
}

const WINDOW: f64 = 30.0;

fn window(seconds: f64) -> u64 {
    (seconds / WINDOW) as u64
}

pub(super) fn marker(seconds: u64) -> String {
    format!("[{:02}:{:02}]", seconds / 60, seconds % 60)
}

/// "[00:00] The login button does nothing. [01:00] Settings crash on open."
pub(super) fn annotate(pieces: &[DictationWord]) -> String {
    let mut out = vec![];
    let mut last = None;
    for p in pieces {
        if swift::trim(&p.text).is_empty() {
            continue;
        }
        let w = window(p.start);
        if last != Some(w) {
            last = Some(w);
            out.push(marker(w * WINDOW as u64));
        }
        out.push(p.text.clone());
    }
    join(out)
}

/// The live words by window of 30 s, each cleaned like the text of the field.
pub(super) fn windows(
    words: &[DictationWord],
    finish: impl Fn(&str) -> String,
) -> Vec<DictationWord> {
    let mut groups: BTreeMap<u64, Vec<&str>> = BTreeMap::new();
    for w in words {
        groups.entry(window(w.start)).or_default().push(&w.text);
    }
    groups
        .into_iter()
        .map(|(k, group)| DictationWord {
            text: finish(&join(group)),
            start: k as f64 * WINDOW,
            end: (k + 1) as f64 * WINDOW,
        })
        .collect()
}

/// What "Make issues" sends to the thread: drafts first, nothing is made before the user says so.
/// `marked`: `DictationView::marked_text`; the field never gets the times.
#[uniffi::export]
pub fn make_issues_prompt(marked: String) -> String {
    format!(
        "Turn this spoken test feedback into GitHub issues, one per problem. Show me the issue drafts first (title, steps, expected, actual, the [mm:ss] moment) and wait for my go before creating any issue.\n\n{marked}"
    )
}

/// Small words that tell French from English.
const FRENCH_WORDS: &str = " le la les un une des de du et est sont je tu il elle nous vous ils elles on que qui quoi dans pour pas ne ce cette ces mon ma mes ton ta tes son sa ses avec sur au aux par plus mais ou donc car si faut fait faire peux peut veux être avoir j'ai c'est d'un d'une qu'il l'on n'est s'il y en à où très bien alors aussi ajoute corrige ouvre fichier bonjour merci ";
const ENGLISH_WORDS: &str = " the a an and is are i you he she we they it that which what in for not no this these my your his her our with on at by more but or so if of to be have has do does can should would will please there here when how from up out just add fix open file hello thanks thank it's i'm don't let's was were been as ";

/// Probability that a text is French, from its small words and its accents; `None` without any.
fn french(text: &str) -> Option<f64> {
    let (mut fr, mut en) = (0.0, 0.0);
    let text = text.to_lowercase().replace('’', "'");
    for w in text.split(|c: char| !c.is_alphanumeric() && c != '\'') {
        let w = w.trim_matches('\'');
        if w.is_empty() {
            continue;
        }
        let known = |list: &str| list.contains(&format!(" {w} "));
        let elided = ["l'", "d'", "j'", "c'", "n'", "s'", "qu'", "m'", "t'"]
            .iter()
            .any(|p| w.starts_with(p));
        if known(FRENCH_WORDS) || elided {
            fr += 1.0;
        }
        if known(ENGLISH_WORDS) {
            en += 1.0;
        }
        if w.contains(['é', 'è', 'ê', 'à', 'ç', 'ù', 'û', 'î', 'ô', 'œ', 'ë', 'ï']) {
            fr += 1.0;
        }
    }
    (fr + en > 0.0).then(|| fr / (fr + en))
}

/// French or English; `None` for a text too short to tell.
pub(super) fn detect(text: &str) -> Option<DictationLanguage> {
    let words = text
        .split(|c| is_space(c) || is_newline(c))
        .filter(|w| !w.is_empty());
    if words.count() < 2 {
        return None;
    }
    match french(text)? {
        p if p >= 0.6 => Some(DictationLanguage::Fr),
        p if p <= 0.4 => Some(DictationLanguage::En),
        _ => None,
    }
}

/// With `Auto` and two languages on the device: which of two recognitions to keep, the higher
/// score. `confidence`: of the recognizer, from 0 to 1.
#[uniffi::export]
pub fn dictation_score(text: String, language: DictationLanguage, confidence: f64) -> f64 {
    let likely = match language {
        DictationLanguage::Auto => 0.0,
        DictationLanguage::Fr => french(&text).unwrap_or(0.0),
        DictationLanguage::En => french(&text).map_or(0.0, |p| 1.0 - p),
    };
    confidence * 0.75 + likely * 0.25
}
