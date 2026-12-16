#if os(macOS)
import Carbon.HIToolbox
import Foundation

/// Global stop shortcut of the bots, stored in KV `bots.stop_hotkey` as a string such as
/// `"ctrl+option+cmd+."`. Parsed into a Carbon virtual key code (physical key, ANSI position)
/// and Carbon modifier mask, ready for `RegisterEventHotKey`.
///
/// A global shortcut needs two of Control, Option and Command (one is enough on a function key):
/// a plain key, Shift plus a key, or an everyday shortcut like ⌘C or ⌃C would be taken away from
/// every other app.
public struct StopHotkey: Equatable, Sendable {
    public static let defaultValue = "ctrl+option+cmd+."

    public let keyCode: UInt32
    public let carbonModifiers: UInt32

    /// Builds a shortcut from a recorded key. Nil with fewer than two of Control, Option and
    /// Command (one on a function key), or for a key that has no name in the spec format.
    public init?(keyCode: UInt32, carbonModifiers: UInt32) {
        let mods = carbonModifiers & Self.allModifiers
        guard let name = Self.keyName(keyCode) else { return nil }
        let strong = (mods & Self.requiredModifiers).nonzeroBitCount
        guard strong >= (Self.isFunctionKey(name) ? 1 : 2) else { return nil }
        self.keyCode = keyCode
        self.carbonModifiers = mods
    }

    /// Parses `mod+mod+key`, case and spaces ignored. Modifiers: `ctrl`/`control`,
    /// `option`/`opt`/`alt`, `shift`, `cmd`/`command`. Key: a letter, a digit, punctuation
    /// (`. , / ; ' [ ] \ - = \``) or a name (`space`, `return`, `tab`, `escape`, `delete`,
    /// `left`, `right`, `up`, `down`, `f1`...`f20`).
    public static func parse(_ s: String) -> StopHotkey? {
        let parts = s.lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, let keyToken = parts.last, !keyToken.isEmpty else { return nil }
        var mods: UInt32 = 0
        for token in parts.dropLast() {
            guard let m = modifierTokens[token] else { return nil }
            mods |= m
        }
        guard let code = keyCodes[keyToken] else { return nil }
        return StopHotkey(keyCode: code, carbonModifiers: mods)
    }

    /// KV value (JSON) to shortcut: an absent or non-string value means the default; a string
    /// that does not parse gives nil (the setting is invalid and nothing is registered).
    public static func fromKV(_ data: Data?) -> StopHotkey? {
        guard let data,
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let s = value as? String else { return parse(defaultValue) }
        return parse(s)
    }

    /// Normalized spec: modifiers in the order ctrl, option, shift, cmd, then the key.
    public var spec: String {
        var parts: [String] = []
        if carbonModifiers & UInt32(controlKey) != 0 { parts.append("ctrl") }
        if carbonModifiers & UInt32(optionKey) != 0 { parts.append("option") }
        if carbonModifiers & UInt32(shiftKey) != 0 { parts.append("shift") }
        if carbonModifiers & UInt32(cmdKey) != 0 { parts.append("cmd") }
        parts.append(Self.keyName(keyCode) ?? "?")
        return parts.joined(separator: "+")
    }

    /// Mac menu glyphs, e.g. `⌃⌥⌘.`.
    public var display: String {
        var s = ""
        if carbonModifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if carbonModifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if carbonModifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if carbonModifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        let name = Self.keyName(keyCode) ?? "?"
        return s + (Self.keyGlyphs[name] ?? name.uppercased())
    }

    // MARK: tables

    static let requiredModifiers = UInt32(controlKey | optionKey | cmdKey)
    static let allModifiers = UInt32(controlKey | optionKey | cmdKey | shiftKey)

    static let modifierTokens: [String: UInt32] = [
        "ctrl": UInt32(controlKey), "control": UInt32(controlKey),
        "option": UInt32(optionKey), "opt": UInt32(optionKey), "alt": UInt32(optionKey),
        "shift": UInt32(shiftKey),
        "cmd": UInt32(cmdKey), "command": UInt32(cmdKey),
    ]

    /// Canonical key names first; aliases map to the same code.
    static let canonicalKeys: [(String, Int)] = [
        ("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D), ("e", kVK_ANSI_E),
        ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J),
        ("k", kVK_ANSI_K), ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O),
        ("p", kVK_ANSI_P), ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T),
        ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W), ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y),
        ("z", kVK_ANSI_Z),
        ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2), ("3", kVK_ANSI_3), ("4", kVK_ANSI_4),
        ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7), ("8", kVK_ANSI_8), ("9", kVK_ANSI_9),
        (".", kVK_ANSI_Period), (",", kVK_ANSI_Comma), ("/", kVK_ANSI_Slash), (";", kVK_ANSI_Semicolon),
        ("'", kVK_ANSI_Quote), ("[", kVK_ANSI_LeftBracket), ("]", kVK_ANSI_RightBracket),
        ("\\", kVK_ANSI_Backslash), ("-", kVK_ANSI_Minus), ("=", kVK_ANSI_Equal), ("`", kVK_ANSI_Grave),
        ("space", kVK_Space), ("return", kVK_Return), ("tab", kVK_Tab), ("escape", kVK_Escape),
        ("delete", kVK_Delete), ("left", kVK_LeftArrow), ("right", kVK_RightArrow),
        ("up", kVK_UpArrow), ("down", kVK_DownArrow),
        ("f1", kVK_F1), ("f2", kVK_F2), ("f3", kVK_F3), ("f4", kVK_F4), ("f5", kVK_F5), ("f6", kVK_F6),
        ("f7", kVK_F7), ("f8", kVK_F8), ("f9", kVK_F9), ("f10", kVK_F10), ("f11", kVK_F11),
        ("f12", kVK_F12), ("f13", kVK_F13), ("f14", kVK_F14), ("f15", kVK_F15), ("f16", kVK_F16),
        ("f17", kVK_F17), ("f18", kVK_F18), ("f19", kVK_F19), ("f20", kVK_F20),
    ]

    static let keyCodes: [String: UInt32] = {
        var d = Dictionary(uniqueKeysWithValues: canonicalKeys.map { ($0.0, UInt32($0.1)) })
        for (alias, name) in [("period", "."), ("comma", ","), ("slash", "/"), ("enter", "return"),
                              ("esc", "escape"), ("backspace", "delete")] {
            d[alias] = d[name]
        }
        return d
    }()

    static let keyNames: [UInt32: String] = Dictionary(uniqueKeysWithValues: canonicalKeys.map { (UInt32($0.1), $0.0) })

    static let keyGlyphs: [String: String] = [
        "space": "Space", "return": "↩", "tab": "⇥", "escape": "⎋", "delete": "⌫",
        "left": "←", "right": "→", "up": "↑", "down": "↓",
    ]

    static func keyName(_ code: UInt32) -> String? { keyNames[code] }

    static func isFunctionKey(_ name: String) -> Bool { name.count > 1 && name.hasPrefix("f") && Int(name.dropFirst()) != nil }
}
#endif
