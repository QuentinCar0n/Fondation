//! How a text names the machine: "Mac" only when it runs macOS, else "computer". The texts of the
//! Apple apps say "Mac" everywhere, and are written here as they are there; each one that names
//! the machine goes through [`machine_text`].
//!
//! The system is the one of the machine on screen, told by the client each time it shows the
//! shell of a machine. Before any machine is known the word is "computer".

use std::borrow::Cow;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum System {
    Mac = 1,
    Other = 2,
}

impl System {
    fn of(os: Option<&str>) -> Self {
        let os = os.unwrap_or_default().trim().to_ascii_lowercase();
        if matches!(os.as_str(), "macos" | "darwin" | "mac os x") {
            System::Mac
        } else {
            System::Other
        }
    }
}

#[cfg(not(test))]
mod shown {
    use super::System;
    use std::sync::atomic::{AtomicU8, Ordering::Relaxed};

    static SHOWN: AtomicU8 = AtomicU8::new(System::Other as u8);

    pub fn set(system: System) {
        SHOWN.store(system as u8, Relaxed);
    }

    pub fn get() -> System {
        if SHOWN.load(Relaxed) == System::Mac as u8 {
            System::Mac
        } else {
            System::Other
        }
    }
}

/// The unit tests compare the texts with the ones of the Apple apps, whose machine is a Mac; each
/// thread has its own so that one test does not change the words of another.
#[cfg(test)]
mod shown {
    use super::System;
    use std::cell::Cell;

    thread_local! {
        static SHOWN: Cell<System> = const { Cell::new(System::Mac) };
    }

    pub fn set(system: System) {
        SHOWN.set(system);
    }

    pub fn get() -> System {
        SHOWN.get()
    }
}

/// The client shows another machine, or none.
pub(crate) fn set_shown(os: Option<&str>) {
    shown::set(System::of(os));
}

/// "Mac" or "computer", for the machine with this system; `None`: the one on screen.
#[uniffi::export]
pub fn machine_word(os: Option<String>) -> String {
    let system = os.map_or_else(shown::get, |os| System::of(Some(&os)));
    match system {
        System::Mac => "Mac".into(),
        System::Other => "computer".into(),
    }
}

/// A text of the Apple apps that names the machine as "Mac", in the words of a machine with this
/// system; `None`: the one on screen.
#[uniffi::export]
pub fn machine_text(text: String, os: Option<String>) -> String {
    if machine_word(os) == "Mac" {
        return text;
    }
    rename(&text).into_owned()
}

/// `machine_text` for the machine on screen.
pub(crate) fn words(text: impl Into<String>) -> String {
    machine_text(text.into(), None)
}

/// Every "Mac" that is a word of its own. At the start of the text it takes a capital.
fn rename(text: &str) -> Cow<'_, str> {
    let mut out = String::new();
    let mut done = 0;
    for (at, found) in text.match_indices("Mac") {
        let after = text[at + found.len()..].chars().next();
        let before = text[..at].chars().next_back();
        let inside = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric());
        // "Macs", "MacBook" and "macOS" are other words.
        if inside(before) || inside(after) {
            continue;
        }
        out.push_str(&text[done..at]);
        out.push_str(if at == 0 { "Computer" } else { "computer" });
        done = at + found.len();
    }
    if done == 0 {
        return Cow::Borrowed(text);
    }
    out.push_str(&text[done..]);
    Cow::Owned(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_mac_is_called_a_mac() {
        let say = |text: &str, os: &str| machine_text(text.into(), Some(os.into()));
        assert_eq!(say("No Mac connected", "macos"), "No Mac connected");
        assert_eq!(say("No Mac connected", "Darwin"), "No Mac connected");
        assert_eq!(say("No Mac connected", "linux"), "No computer connected");
        assert_eq!(
            say("Your Mac's screen.", "windows"),
            "Your computer's screen."
        );
        assert_eq!(say("Mac is offline", ""), "Computer is offline");
        assert_eq!(
            say("MacBook Pro, macOS, Macs, iMac", "linux"),
            "MacBook Pro, macOS, Macs, iMac"
        );
    }

    /// One text of each area, on a machine with Linux.
    #[test]
    fn the_texts_of_the_core_follow_the_machine() {
        set_shown(Some("linux"));
        let texts = [
            crate::logic::failures::action_failure_text(0, String::new()),
            crate::logic::failures::action_failure_text(500, String::new()),
            crate::logic::account::presence_proof::presence_reason(" ".into()),
        ];
        for t in texts {
            assert!(t.contains("computer") && !t.contains("Mac"), "{t}");
        }
        set_shown(Some("macos"));
        assert!(
            crate::logic::failures::action_failure_text(0, String::new()).starts_with("Your Mac")
        );
    }
}
