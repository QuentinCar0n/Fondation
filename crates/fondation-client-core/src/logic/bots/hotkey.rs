//! The shortcut that stops every bot, from any app (`StopHotkey.swift`): the text
//! `ctrl+option+cmd+.` kept on the machine under `bots.stop_hotkey`. The app gives it to the
//! system, with its own names for the keys.

use serde_json::Value;

use crate::logic::swift::trim_spaces;

const DEFAULT: &str = "ctrl+option+cmd+.";

/// A valid shortcut.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct StopHotkey {
    pub ctrl: bool,
    /// Alt on Windows.
    pub option: bool,
    pub shift: bool,
    /// The Windows key on Windows.
    pub cmd: bool,
    /// One character, or `space`, `return`, `tab`, `escape`, `delete`, `left`, `right`, `up`,
    /// `down`, `f1` to `f20`.
    pub key: String,
}

fn canonical_key(token: &str) -> Option<String> {
    let name = match token {
        "period" => ".",
        "comma" => ",",
        "slash" => "/",
        "enter" => "return",
        "esc" => "escape",
        "backspace" => "delete",
        other => other,
    };
    let mut chars = name.chars();
    let one = match (chars.next(), chars.next()) {
        (Some(c), None) => {
            c.is_ascii_lowercase() || c.is_ascii_digit() || ".,/;'[]\\-=`".contains(c)
        }
        _ => false,
    };
    let named = matches!(
        name,
        "space" | "return" | "tab" | "escape" | "delete" | "left" | "right" | "up" | "down"
    );
    (one || named || is_function_key(name)).then(|| name.into())
}

fn is_function_key(name: &str) -> bool {
    let number = name.strip_prefix('f').filter(|n| !n.starts_with('0'));
    number
        .and_then(|n| n.parse().ok())
        .is_some_and(|n: u8| (1..=20).contains(&n))
}

/// A shortcut recorded by the user, or none when it would take an everyday one from other apps:
/// it needs two of Control, Option and Command (Shift does not count), or one with a function key.
#[uniffi::export]
pub fn check_stop_hotkey(hotkey: StopHotkey) -> Option<StopHotkey> {
    let key = canonical_key(&hotkey.key.to_lowercase())?;
    let strong = [hotkey.ctrl, hotkey.option, hotkey.cmd]
        .into_iter()
        .filter(|m| *m);
    let needed = if is_function_key(&key) { 1 } else { 2 };
    (strong.count() >= needed).then_some(StopHotkey { key, ..hotkey })
}

fn parse(text: &str) -> Option<StopHotkey> {
    let lower = text.to_lowercase();
    let mut parts: Vec<&str> = lower.split('+').map(trim_spaces).collect();
    let key = parts.pop()?.to_string();
    let mut h = StopHotkey {
        ctrl: false,
        option: false,
        shift: false,
        cmd: false,
        key,
    };
    for part in parts {
        match part {
            "ctrl" | "control" => h.ctrl = true,
            "option" | "opt" | "alt" => h.option = true,
            "shift" => h.shift = true,
            "cmd" | "command" => h.cmd = true,
            _ => return None,
        }
    }
    check_stop_hotkey(h)
}

/// The value of `bots.stop_hotkey`. Nothing stored, or not a text: the default. A text that is no
/// valid shortcut: none, and nothing is given to the system.
#[uniffi::export]
pub fn stop_hotkey(stored: Option<String>) -> Option<StopHotkey> {
    let value = stored.and_then(|s| serde_json::from_str::<Value>(&s).ok());
    parse(value.as_ref().and_then(Value::as_str).unwrap_or(DEFAULT))
}

/// The text to store (as a JSON string): Control, Option, Shift, Command, then the key.
#[uniffi::export]
pub fn stop_hotkey_text(hotkey: StopHotkey) -> String {
    let mut parts = Vec::new();
    for (on, name) in [
        (hotkey.ctrl, "ctrl"),
        (hotkey.option, "option"),
        (hotkey.shift, "shift"),
        (hotkey.cmd, "cmd"),
    ] {
        if on {
            parts.push(name);
        }
    }
    parts.push(&hotkey.key);
    parts.join("+")
}

/// How it shows: "⌃⌥⌘." with the glyphs of the Mac, else "Ctrl+Alt+Win+.".
#[uniffi::export]
pub fn stop_hotkey_label(hotkey: StopHotkey, mac_glyphs: bool) -> String {
    let h = hotkey;
    let key = |glyph: &str, name: &str| if mac_glyphs { glyph } else { name }.to_string();
    let last = match h.key.as_str() {
        "space" => "Space".into(),
        "return" => key("↩", "Enter"),
        "tab" => key("⇥", "Tab"),
        "escape" => key("⎋", "Esc"),
        "delete" => key("⌫", "Backspace"),
        "left" => key("←", "Left"),
        "right" => key("→", "Right"),
        "up" => key("↑", "Up"),
        "down" => key("↓", "Down"),
        other => other.to_uppercase(),
    };
    let mut parts = Vec::new();
    for (on, glyph, name) in [
        (h.ctrl, "⌃", "Ctrl"),
        (h.option, "⌥", "Alt"),
        (h.shift, "⇧", "Shift"),
        (h.cmd, "⌘", "Win"),
    ] {
        if on {
            parts.push(key(glyph, name));
        }
    }
    parts.push(last);
    parts.join(if mac_glyphs { "" } else { "+" })
}
