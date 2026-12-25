//! What a message sent during a turn says to the running task (#11), from its words alone: fixed lists in
//! English and in French, no model. Unsure means no cue, so the message waits.
//!
//! Every list is read the way the message is: lower case, no accent, no punctuation, "don't" as two words.

/// What a message says to the running task.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Cue {
    /// "stop", "attends".
    Stop,
    /// "no, ...", "tu as oublié ...", "and do the same there".
    Correction,
}

/// Words that stop the running task: about it even when another message waits.
#[rustfmt::skip]
const STOP: &[&str] = &[
    "stop", "wait", "hold on", "arrête", "arrêtez", "attends", "attendez", "attend",
];

/// Openings that correct the running task.
#[rustfmt::skip]
const CORRECTION: &[&str] = &[
    "no", "nope", "not that", "not this", "not there", "not here", "instead", "rather",
    "don't", "dont", "do not", "wrong", "skip", "ignore", "never mind", "nevermind",
    "forget about", "just do", "only do", "you forgot", "you missed", "i meant", "that's not",
    "thats not", "that is not", "it still", "still not", "it doesn't work",
    "you didn't", "i said", "it's too", "that's too", "that looks too", "revert", "undo",
    //
    "non", "pas ça", "pas là", "pas ici", "pas comme ça", "plutôt", "au lieu",
    "ne", "n'", "mauvais", "mauvaise", "faux", "saute", "laisse tomber", "oublie", "oubliez",
    "fais juste", "fais seulement", "tu as oublié", "t'as oublié", "vous avez oublié",
    "je voulais dire", "c'est pas", "ce n'est pas", "c'était pas", "ça échoue", "ça marche pas",
    "ça ne marche pas", "ça marche toujours pas", "toujours pas", "nan", "pas besoin", "j'ai dit",
    "tu n'as pas", "tu as pas", "t'as pas", "c'est trop", "annule ta", "annule ça",
    "annule la dernière",
];

/// Openings that start a new subject as often as a correction: alone they say nothing. What follows them
/// decides ("mais non"), or a word that points at the running task ("and do it here").
#[rustfmt::skip]
const LINKS: &[&str] = &["also", "and", "actually", "but", "aussi", "et", "en fait", "mais"];

/// Openings that only look like a correction: "n'oublie pas de réserver la salle", "no idea if you saw it".
#[rustfmt::skip]
const NO_CUE: &[&str] = &[
    "don't forget", "dont forget", "do not forget", "no idea", "oublie pas", "oubliez pas",
    "n'oublie pas", "n'oubliez pas",
];

/// Words said before the cue ("euh, non", "please don't").
#[rustfmt::skip]
const FILLERS: &[&str] = &[
    "euh", "heu", "uh", "um", "hm", "hmm", "oh", "ah", "ok", "okay", "hey", "bon", "oops", "oups",
    "sorry", "pardon", "please", "s'il te plaît", "s'il vous plaît", "stp", "svp",
];

/// Another subject, or not now, wherever they are: they win over every cue but a stop word.
#[rustfmt::skip]
const OTHER_SUBJECT: &[&str] = &[
    "then", "after that", "afterwards", "unrelated", "not related", "nothing to do with",
    "by the way", "btw", "another thing", "something else", "another subject", "different subject",
    "different topic", "new task", "while I think of it", "when you can",
    "no rush", "no hurry", "not urgent", "when you're done", "when you are done", "this morning",
    "this afternoon", "tonight", "yesterday", "last week", "next week",
    //
    "ensuite", "après ça", "après cela", "rien à voir", "au fait", "autre chose", "autre sujet",
    "tant que j'y pense", "quand tu peux",
    "nouvelle tâche", "pas urgent", "non urgent", "rien d'urgent", "quand tu as fini",
    "quand tu auras fini", "ce matin", "cet après-midi", "ce soir", "hier", "semaine dernière",
    "semaine prochaine",
];

/// Not now, but only as the first words (also right after a cue: "and tomorrow ...") or the last ones:
/// "non, mets-le après le titre" is a correction.
#[rustfmt::skip]
const LATER_AT_AN_END: &[&str] = &["later", "tomorrow", "plus tard", "demain", "après", "sinon"];
const LATER_AT_THE_START: &[&str] = &["next", "after", "puis"];

#[rustfmt::skip]
const QUESTIONS: &[&str] = &[
    "what", "who", "when", "where", "how", "why", "which", "quel", "quelle", "quels", "quelles",
    "qui", "quand", "où", "comment", "pourquoi", "combien", "est-ce que", "qu'est-ce",
];

/// A choice between two things, anywhere in a short message: "use Postgres instead".
const REPLACEMENT: &[&str] = &["instead", "rather than", "plutôt", "au lieu"];
const ALSO: &[&str] = &["aussi", "also", "too", "as well"];
/// The running task, pointed at. "là" keeps its accent: "la" is an article.
const POINTERS: &[&str] = &["ça", "ici", "dedans"];
const LAST_POINTERS: &[&str] = &["that", "this", "it", "here", "there", "la"];
/// Longer than this, "instead" or "aussi" in the middle says little about the whole message.
const SHORT: usize = 12;

/// The cue of `text`, the person's own words.
pub(super) fn cue(text: &str) -> Option<Cue> {
    let all = words(text);
    let said = after(&all, FILLERS);
    let rest = after(said, LINKS);
    if opens(rest, STOP).is_some() {
        return Some(Cue::Stop);
    }
    let correction = opens(rest, CORRECTION);
    let corrected = &rest[correction.unwrap_or(0)..];
    if about_another_subject(&[said, rest, corrected]) || opens(rest, NO_CUE).is_some() {
        return None;
    }
    let linked = rest.len() < said.len();
    (correction.is_some() || corrects_inside(rest, linked)).then_some(Cue::Correction)
}

/// What is left of `said` after every opening of `phrases`.
fn after<'a>(mut said: &'a [String], phrases: &[&str]) -> &'a [String] {
    while let Some(n) = opens(said, phrases) {
        said = &said[n..];
    }
    said
}

/// `starts`: the message, then the message without its first cue.
fn about_another_subject(starts: &[&[String]; 3]) -> bool {
    let said = starts[0];
    has(said, OTHER_SUBJECT)
        || starts.iter().any(|w| {
            opens(w, LATER_AT_AN_END).is_some() || opens(w, LATER_AT_THE_START).is_some()
        })
        // "celui d'après" names a thing, not a moment.
        || (ends(said, LATER_AT_AN_END) && !ends(said, &["d'après"]))
}

/// A short message that corrects further on: "utilise plutôt Postgres", "ajoute aussi un test pour ça".
/// `linked`: it opened with one of [`LINKS`].
fn corrects_inside(rest: &[String], linked: bool) -> bool {
    if rest.len() > SHORT || opens(rest, QUESTIONS).is_some() {
        return false;
    }
    let mut end = rest;
    for tail in [&["too"][..], &["also"], &["as", "well"], &["aussi"]] {
        if end.ends_with(&tail.iter().map(|w| w.to_string()).collect::<Vec<_>>()) {
            end = &end[..end.len() - tail.len()];
        }
    }
    let points = has(rest, POINTERS) || rest.iter().any(|w| w == "là") || ends(end, LAST_POINTERS);
    has(rest, REPLACEMENT) || (points && (linked || has(rest, ALSO)))
}

/// The words of `text` in lower case, with no accent and no punctuation. "là" stays as it is.
fn words(text: &str) -> Vec<String> {
    let lower = text.to_lowercase();
    lower
        .split(|c: char| !c.is_alphanumeric() && !('\u{300}'..='\u{36f}').contains(&c))
        .filter(|w| !w.is_empty())
        .map(|w| match w {
            "là" | "la\u{300}" => "là".to_string(),
            _ => plain(w),
        })
        .collect()
}

fn plain(word: &str) -> String {
    let mut out = String::with_capacity(word.len());
    for c in word.chars() {
        match c {
            'à' | 'â' | 'ä' => out.push('a'),
            'é' | 'è' | 'ê' | 'ë' => out.push('e'),
            'î' | 'ï' => out.push('i'),
            'ô' | 'ö' => out.push('o'),
            'ù' | 'û' | 'ü' => out.push('u'),
            'ç' => out.push('c'),
            // An accent written after its letter.
            '\u{300}'..='\u{36f}' => {}
            _ => out.push(c),
        }
    }
    out
}

/// `said` starts with the words of `phrase`.
fn starts(said: &[String], phrase: &[String]) -> bool {
    let same = |a: &String, b: &String| plain(a) == plain(b);
    said.len() >= phrase.len() && said.iter().zip(phrase).all(|(a, b)| same(a, b))
}

/// How many words of `said` the longest of `phrases` that opens it takes.
fn opens(said: &[String], phrases: &[&str]) -> Option<usize> {
    let found = phrases.iter().map(|p| words(p));
    found.filter(|p| starts(said, p)).map(|p| p.len()).max()
}

fn has(said: &[String], phrases: &[&str]) -> bool {
    (0..said.len()).any(|at| opens(&said[at..], phrases).is_some())
}

fn ends(said: &[String], phrases: &[&str]) -> bool {
    phrases
        .iter()
        .map(|p| words(p))
        .any(|p| said.len() >= p.len() && starts(&said[said.len() - p.len()..], &p))
}
