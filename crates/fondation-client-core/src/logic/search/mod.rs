//! SEARCH: the words around a search, what a result highlights, the find bar of the terminal and
//! the engine of the address bar.

pub mod palette;

use unicode_segmentation::UnicodeSegmentation;

use super::percent;
use super::state::DeviceState;
use super::swift;

/// Wait after a keystroke before the file names are searched (ms).
pub const FILE_SEARCH_DEBOUNCE_MS: u32 = 180;
/// Most names asked for.
pub const FILE_SEARCH_LIMIT: u32 = 200;
/// Most content matches the machine gives: at this count there may be more.
pub const CONTENT_SEARCH_CAP: u32 = 40;

/// Numbers of the files search, for the app's timers and calls.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct FileSearchLimits {
    pub debounce_ms: u32,
    pub name_limit: u32,
    pub content_cap: u32,
}

#[uniffi::export]
pub fn file_search_limits() -> FileSearchLimits {
    FileSearchLimits {
        debounce_ms: FILE_SEARCH_DEBOUNCE_MS,
        name_limit: FILE_SEARCH_LIMIT,
        content_cap: CONTENT_SEARCH_CAP,
    }
}

/// The lines under the results of the files search.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileSearchText {
    /// `false` for a blank query: the tree shows.
    pub active: bool,
    /// No file name matches.
    pub empty_names: Option<String>,
    /// Under the button "Search in file contents": nothing found, or more than shown.
    pub contents_note: Option<String>,
}

/// `content_hits`: `None` while the contents were not searched for this query.
#[uniffi::export]
pub fn file_search_text(
    query: String,
    searching: bool,
    name_hits: u32,
    content_hits: Option<u32>,
) -> FileSearchText {
    let active = !swift::trim_spaces(&query).is_empty();
    FileSearchText {
        active,
        empty_names: (active && !searching && name_hits == 0)
            .then(|| format!("No files match \u{201C}{query}\u{201D}")),
        contents_note: content_hits.filter(|_| active).and_then(|n| match n {
            0 => Some("No matches in file contents".into()),
            CONTENT_SEARCH_CAP.. => Some("More matches available. Refine your search.".into()),
            _ => None,
        }),
    }
}

/// The find bar of a terminal.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalFind {
    /// Lines that match; scroll to the first one.
    pub lines: Vec<u32>,
    /// `3 matches`, `No results`, or empty without a search.
    pub counter: String,
}

#[uniffi::export]
pub fn terminal_find(lines: Vec<String>, query: String) -> TerminalFind {
    let needle = swift::trim(&query).to_lowercase();
    if needle.is_empty() {
        return TerminalFind {
            lines: Vec::new(),
            counter: String::new(),
        };
    }
    let hits: Vec<u32> = lines
        .iter()
        .enumerate()
        .filter(|(_, l)| l.to_lowercase().contains(&needle))
        .map(|(i, _)| i as u32)
        .collect();
    TerminalFind {
        counter: match hits.len() {
            0 => "No results".into(),
            n => format!("{n} matches"),
        },
        lines: hits,
    }
}

/// A part of a text, in UTF-16 units.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TextRange {
    pub start: u32,
    pub end: u32,
}

/// One search result as its row shows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SearchExcerpt {
    /// `You:` or `Agent:`; `None` when the machine does not know the author.
    pub prefix: Option<String>,
    pub from_user: bool,
    /// The passage on one line.
    pub text: String,
    /// The words of the query in `text`, to write in bold. Ranges of two words may overlap.
    pub highlights: Vec<TextRange>,
}

/// Case and accents do not count.
fn token_ranges(text: &str, query: &str) -> Vec<TextRange> {
    // One entry per folded scalar of a character: where the character starts and ends.
    let mut folded: Vec<(char, TextRange, bool, bool)> = Vec::new();
    let mut at = 0;
    for g in text.graphemes(true) {
        let range = TextRange {
            start: at,
            end: at + swift::utf16_len(g),
        };
        at = range.end;
        let chars: Vec<char> = swift::fold(g).chars().collect();
        let last = chars.len().saturating_sub(1);
        for (i, c) in chars.into_iter().enumerate() {
            folded.push((c, range, i == 0, i == last));
        }
    }
    let mut out = Vec::new();
    for token in query.split_whitespace() {
        let token: Vec<char> = swift::fold(token).chars().collect();
        if token.is_empty() {
            continue;
        }
        let mut i = 0;
        while i + token.len() <= folded.len() {
            let run = &folded[i..i + token.len()];
            // A match starts and ends on whole characters.
            let hit =
                run[0].2 && run[run.len() - 1].3 && run.iter().zip(&token).all(|(f, t)| f.0 == *t);
            if hit {
                out.push(TextRange {
                    start: run[0].1.start,
                    end: run[run.len() - 1].1.end,
                });
                i += token.len();
            } else {
                i += 1;
            }
        }
    }
    out.sort_by_key(|r| r.start);
    out
}

/// `source`: the author the machine gives (`user`, `agent`, `assistant`).
#[uniffi::export]
pub fn search_excerpt(snippet: String, source: Option<String>, query: String) -> SearchExcerpt {
    let text = snippet.replace('\n', " ");
    SearchExcerpt {
        prefix: match source.as_deref() {
            Some("user") => Some("You:".into()),
            Some("agent" | "assistant") => Some("Agent:".into()),
            _ => None,
        },
        from_user: source.as_deref() == Some("user"),
        highlights: token_ranges(&text, &query),
        text,
    }
}

/// Characters `URLComponents` keeps in a query (`CharacterSet.urlQueryAllowed`), beyond letters
/// and digits.
const QUERY_ALLOWED: &str = "!$&'()*+,-./:;=?@_~";

/// A custom search URL: http or https, with `%s` where the words go.
#[uniffi::export]
pub fn is_search_template(template: String) -> bool {
    let t = swift::trim_spaces(&template);
    (t.starts_with("http://") || t.starts_with("https://"))
        && t.contains("%s")
        && reqwest::Url::parse(&t.replace("%s", "q")).is_ok()
}

/// The page the address bar opens for words, with the engine saved on this device. An invalid
/// custom URL falls back to DuckDuckGo.
#[uniffi::export]
pub fn browser_search_url(state: &DeviceState, query: String) -> String {
    let q = percent::encode(&query, QUERY_ALLOWED);
    let engine = state.pref_str("pref.browser.searchEngine");
    let base = match engine.as_deref() {
        Some("google") => "https://www.google.com/search?q=",
        Some("bing") => "https://www.bing.com/search?q=",
        Some("kagi") => "https://kagi.com/search?q=",
        Some("custom") => {
            let t = state.pref_str("pref.browser.searchURL").unwrap_or_default();
            if is_search_template(t.clone()) {
                return swift::trim_spaces(&t).replace("%s", &q);
            }
            "https://duckduckgo.com/?q="
        }
        _ => "https://duckduckgo.com/?q=",
    };
    format!("{base}{q}")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from the files panel (`SurfaceViews.swift`).
    #[test]
    fn the_files_search_says_what_it_found() {
        let t = |q: &str, searching, names, contents| {
            file_search_text(q.into(), searching, names, contents)
        };
        assert!(!t("  ", false, 0, Some(0)).active);
        assert_eq!(t("  ", false, 0, Some(0)).empty_names, None);
        assert_eq!(t("ab", true, 0, None).empty_names, None);
        assert_eq!(
            t("ab", false, 0, None).empty_names.as_deref(),
            Some("No files match “ab”")
        );
        assert_eq!(t("ab", false, 1, None).empty_names, None);
        assert_eq!(
            t("ab", false, 1, Some(0)).contents_note.as_deref(),
            Some("No matches in file contents")
        );
        assert_eq!(t("ab", false, 1, Some(39)).contents_note, None);
        assert!(
            t("ab", false, 1, Some(40))
                .contents_note
                .unwrap()
                .starts_with("More matches")
        );
    }

    /// Written from the terminal panel.
    #[test]
    fn terminal_find_counts_lines() {
        let lines = || vec!["Make all".to_string(), "ok".into(), "make: done".into()];
        let f = terminal_find(lines(), " MAKE ".into());
        assert_eq!((f.lines, f.counter.as_str()), (vec![0, 2], "2 matches"));
        assert_eq!(terminal_find(lines(), "zz".into()).counter, "No results");
        assert_eq!(terminal_find(lines(), " ".into()).counter, "");
    }

    /// Written from `SearchMatchText`.
    #[test]
    fn excerpts_mark_every_word_of_the_query() {
        let e = search_excerpt(
            "Le Café\n😀 cafe\u{301} fin".into(),
            Some("user".into()),
            "CAFE  fin".into(),
        );
        assert_eq!(e.prefix.as_deref(), Some("You:"));
        assert_eq!(e.text, "Le Café 😀 cafe\u{301} fin");
        let r = |start, end| TextRange { start, end };
        assert_eq!(e.highlights, [r(3, 7), r(11, 16), r(17, 20)]);
        let e = search_excerpt("aaaa".into(), Some("assistant".into()), "aa aaa".into());
        assert_eq!(e.prefix.as_deref(), Some("Agent:"));
        assert_eq!(e.highlights, [r(0, 2), r(0, 3), r(2, 4)]);
        assert_eq!(
            search_excerpt("x".into(), Some("tool".into()), String::new()).prefix,
            None
        );
    }

    /// Written from `BrowserSearch.swift`.
    #[test]
    fn the_engine_saved_on_the_device_builds_the_address() {
        let d = DeviceState::in_memory();
        let url = |q: &str| browser_search_url(&d, q.into());
        assert_eq!(url("a b&c#é"), "https://duckduckgo.com/?q=a%20b&c%23%C3%A9");
        let set = |k: &str, v: &str| d.set_pref(k, v.into()).unwrap();
        for (engine, base) in [
            ("google", "https://www.google.com/search?q=x"),
            ("bing", "https://www.bing.com/search?q=x"),
            ("kagi", "https://kagi.com/search?q=x"),
            ("other", "https://duckduckgo.com/?q=x"),
            ("custom", "https://duckduckgo.com/?q=x"),
        ] {
            set("pref.browser.searchEngine", engine);
            assert_eq!(url("x"), base);
        }
        set("pref.browser.searchURL", " https://s.example/%s?again=%s ");
        assert_eq!(url("a b"), "https://s.example/a%20b?again=a%20b");
        for bad in ["ftp://x/%s", "https://x/", "https://%s :x"] {
            assert!(!is_search_template(bad.into()), "{bad}");
        }
    }
}
