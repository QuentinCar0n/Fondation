//! Keyboard tables (`DesktopKeyMap.swift`): USB HID usages (page 0x07) to the virtual key codes of
//! macOS. Android and Windows first turn their own key code into the HID usage.

use super::input::DesktopModifier;

const LETTERS: [u16; 26] = [
    0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E, // a to m
    0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06, // n to z
];
/// 1 to 9, then 0.
const DIGITS: [u16; 10] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D];
/// Usages 0x28 to 0x45: Return to F12.
const RETURN_TO_F12: [u16; 30] = [
    0x24, 0x35, 0x33, 0x30, 0x31, // Return, Escape, Backspace, Tab, space
    0x1B, 0x18, 0x21, 0x1E, 0x2A, 0x2A, // - = [ ] \ and the non-US #
    0x29, 0x27, 0x32, 0x2B, 0x2F, 0x2C, 0x39, // ; ' ` , . / and caps lock
    0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, // F1 to F12
];
/// Usages 0x49 to 0x64: Insert (Help on a Mac) to the ISO key.
const INSERT_TO_ISO: [u16; 28] = [
    0x72, 0x73, 0x74, 0x75, 0x77, 0x79, // Insert, Home, Page Up, Delete, End, Page Down
    0x7C, 0x7B, 0x7D, 0x7E, // right, left, down, up
    0x47, 0x4B, 0x43, 0x4E, 0x45, 0x4C, // keypad: Num Lock / * - + Enter
    0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C, 0x52,
    0x41, // keypad: 1 to 9, 0, dot
    0x0A,
];
/// Usages 0x67 to 0x6F: keypad =, F13 to F20.
const F13_TO_F20: [u16; 9] = [0x51, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A];
/// Usages 0xE0 to 0xE7: Control, Shift, Option, Command, left then right.
const MODIFIERS: [u16; 8] = [0x3B, 0x38, 0x3A, 0x37, 0x3E, 0x3C, 0x3D, 0x36];

pub(crate) const RETURN: u16 = 0x24;
pub(crate) const TAB: u16 = 0x30;
pub(crate) const DELETE: u16 = 0x33;
pub(crate) const ESCAPE: u16 = 0x35;
pub(crate) const LEFT: u16 = 0x7B;
pub(crate) const RIGHT: u16 = 0x7C;
pub(crate) const DOWN: u16 = 0x7D;
pub(crate) const UP: u16 = 0x7E;
pub(crate) const V: u16 = 0x09;

/// The macOS key code of a HID usage; none for a key the Mac does not have (ignore it).
#[uniffi::export]
pub fn mac_key_code(hid_usage: u32) -> Option<u16> {
    let at = |table: &[u16], first: u32| table.get((hid_usage - first) as usize).copied();
    match hid_usage {
        0x04..=0x1D => at(&LETTERS, 0x04),
        0x1E..=0x27 => at(&DIGITS, 0x1E),
        0x28..=0x45 => at(&RETURN_TO_F12, 0x28),
        0x49..=0x64 => at(&INSERT_TO_ISO, 0x49),
        0x67..=0x6F => at(&F13_TO_F20, 0x67),
        0x75 => Some(0x72),
        0x7F => Some(0x4A), // mute
        0x80 => Some(0x48),
        0x81 => Some(0x49),
        0x85 => Some(0x5F), // JIS keypad comma
        0x87 => Some(0x5E),
        0x89 => Some(0x5D),
        0x90 => Some(0x68), // Kana
        0x91 => Some(0x66), // Eisu
        0xE0..=0xE7 => at(&MODIFIERS, 0xE0),
        _ => None,
    }
}

/// The modifier a HID usage is, left or right.
#[uniffi::export]
pub fn desktop_modifier_of(hid_usage: u32) -> Option<DesktopModifier> {
    match hid_usage {
        0xE0 | 0xE4 => Some(DesktopModifier::Ctrl),
        0xE1 | 0xE5 => Some(DesktopModifier::Shift),
        0xE2 | 0xE6 => Some(DesktopModifier::Opt),
        0xE3 | 0xE7 => Some(DesktopModifier::Cmd),
        _ => None,
    }
}

/// The key of a US layout that writes `c`, and whether Shift is held.
pub(crate) fn key_for(c: &str) -> Option<(u16, bool)> {
    const PLAIN: &str = "-=[]\\;'`,./ \t\n";
    const PLAIN_CODES: [u16; 14] = [
        0x1B, 0x18, 0x21, 0x1E, 0x2A, 0x29, 0x27, 0x32, 0x2B, 0x2F, 0x2C, 0x31, 0x30, 0x24,
    ];
    const SHIFTED: &str = "!@#$%^&*()_+{}|:\"~<>?";
    const SHIFTED_CODES: [u16; 21] = [
        0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D, 0x1B, 0x18, 0x21, 0x1E, 0x2A,
        0x29, 0x27, 0x32, 0x2B, 0x2F, 0x2C,
    ];
    let mut chars = c.chars();
    let (c, None) = (chars.next()?, chars.next()) else {
        return None;
    };
    match c {
        'a'..='z' => Some((LETTERS[c as usize - 'a' as usize], false)),
        'A'..='Z' => Some((LETTERS[c as usize - 'A' as usize], true)),
        // U+212A KELVIN SIGN is a k in lower case.
        '\u{212A}' => Some((LETTERS[10], true)),
        '1'..='9' => Some((DIGITS[c as usize - '1' as usize], false)),
        '0' => Some((DIGITS[9], false)),
        _ => {
            let plain = PLAIN.find(c).map(|i| (PLAIN_CODES[i], false));
            plain.or_else(|| SHIFTED.find(c).map(|i| (SHIFTED_CODES[i], true)))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn letters_digits_and_common_keys() {
        for (usage, code) in [
            (0x04, 0x00), // a
            (0x06, 0x08), // c
            (0x19, 0x09), // v
            (0x1D, 0x06), // z
            (0x1E, 0x12), // 1
            (0x22, 0x17), // 5
            (0x27, 0x1D), // 0
            (0x28, 0x24), // Return
            (0x29, 0x35), // Escape
            (0x2A, 0x33), // Backspace
            (0x2B, 0x30), // Tab
            (0x2C, 0x31), // space
            (0x4C, 0x75), // Delete
            (0x3A, 0x7A), // F1
            (0x45, 0x6F), // F12
            (0x64, 0x0A), // ISO
            // The other rows of the Swift table.
            (0x32, 0x2A),
            (0x38, 0x2C),
            (0x39, 0x39),
            (0x3E, 0x60),
            (0x49, 0x72),
            (0x4E, 0x79),
            (0x53, 0x47),
            (0x58, 0x4C),
            (0x59, 0x53),
            (0x60, 0x5B),
            (0x62, 0x52),
            (0x63, 0x41),
            (0x67, 0x51),
            (0x68, 0x69),
            (0x6B, 0x6A),
            (0x6F, 0x5A),
            (0x75, 0x72),
            (0x7F, 0x4A),
            (0x80, 0x48),
            (0x81, 0x49),
            (0x85, 0x5F),
            (0x87, 0x5E),
            (0x89, 0x5D),
            (0x90, 0x68),
            (0x91, 0x66),
        ] {
            assert_eq!(mac_key_code(usage), Some(code), "usage {usage:#x}");
        }
    }

    #[test]
    fn arrows_and_modifier_keys() {
        for (usage, code) in [
            (0x4F, RIGHT),
            (0x50, LEFT),
            (0x51, DOWN),
            (0x52, UP),
            (0xE0, 0x3B),
            (0xE1, 0x38),
            (0xE2, 0x3A),
            (0xE3, 0x37),
            (0xE4, 0x3E),
            (0xE5, 0x3C),
            (0xE6, 0x3D),
            (0xE7, 0x36),
        ] {
            assert_eq!(mac_key_code(usage), Some(code), "usage {usage:#x}");
        }
        assert_eq!(desktop_modifier_of(0xE7), Some(DesktopModifier::Cmd));
        assert_eq!(desktop_modifier_of(0xE6), Some(DesktopModifier::Opt));
        assert_eq!(desktop_modifier_of(0x04), None);
        for none in [0x00, 0x03, 0x46, 0x48, 0x65, 0x66, 0x70, 0x82, 0xDF, 0xE8] {
            assert_eq!(mac_key_code(none), None, "usage {none:#x}");
        }
    }

    #[test]
    fn every_code_fits_the_protocol_range() {
        let codes: Vec<u16> = (0..=0xFF).filter_map(mac_key_code).collect();
        assert!(codes.iter().all(|c| *c <= 127));
        // The entries of the Swift table: letters, digits and 84 others.
        assert_eq!(codes.len(), 26 + 10 + 84);
        let letters: HashSet<_> = (0x04..=0x1D).filter_map(mac_key_code).collect();
        assert_eq!(letters.len(), 26);
    }

    #[test]
    fn characters_for_sticky_shortcuts() {
        assert_eq!(key_for("c"), Some((0x08, false)));
        assert_eq!(key_for("C"), Some((0x08, true)));
        assert_eq!(key_for("?"), Some((0x2C, true)));
        assert_eq!(key_for("\\"), Some((0x2A, false)));
        assert_eq!(key_for("\n"), Some((RETURN, false)));
        assert_eq!(key_for("0"), Some((0x1D, false)));
        assert_eq!(key_for("\""), Some((0x27, true)));
        assert_eq!(key_for("é"), None);
        assert_eq!(key_for("ab"), None);
    }
}
