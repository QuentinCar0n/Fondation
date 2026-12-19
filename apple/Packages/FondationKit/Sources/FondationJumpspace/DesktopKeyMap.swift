import Foundation
import FondationKit

// Bureau à distance : codes HID du clavier (`UIKeyboardHIDUsage`, page 0x07) vers codes de touches
// virtuelles macOS (`kVK_*` de Carbon), et drapeaux de modificateurs. Neutre vis-à-vis de la
// plateforme : seules les valeurs brutes servent, le fichier compile aussi sur macOS.

public enum DesktopKeyMap {
    /// Code virtuel macOS d'une touche HID. `nil` : touche sans équivalent (ignorée).
    public static func macKeyCode(hidUsage: Int) -> UInt16? {
        table[hidUsage]
    }

    /// Modificateur porté par une touche HID de modificateur (Ctrl, Maj, Option, Cmd, gauche et droite).
    public static func modifier(hidUsage: Int) -> DesktopModifier? {
        switch hidUsage {
        case 0xE0, 0xE4: .ctrl
        case 0xE1, 0xE5: .shift
        case 0xE2, 0xE6: .opt
        case 0xE3, 0xE7: .cmd
        default: nil
        }
    }

    /// Bits de `UIKeyModifierFlags` (valeurs brutes, identiques à `NSEvent.ModifierFlags`).
    public enum UIKeyFlag {
        public static let alphaShift = 1 << 16
        public static let shift = 1 << 17
        public static let control = 1 << 18
        public static let alternate = 1 << 19
        public static let command = 1 << 20
        public static let numericPad = 1 << 21
        public static let function = 1 << 23
    }

    /// Modificateurs tenus d'après les drapeaux bruts d'un `UIKey`. Verr. Maj et pavé numérique
    /// ne sont pas des modificateurs de la spec : ignorés.
    public static func modifiers(uiKeyFlags raw: Int) -> Set<DesktopModifier> {
        var m: Set<DesktopModifier> = []
        if raw & UIKeyFlag.command != 0 { m.insert(.cmd) }
        if raw & UIKeyFlag.alternate != 0 { m.insert(.opt) }
        if raw & UIKeyFlag.control != 0 { m.insert(.ctrl) }
        if raw & UIKeyFlag.shift != 0 { m.insert(.shift) }
        if raw & UIKeyFlag.function != 0 { m.insert(.fn) }
        return m
    }

    /// Commande d'une touche matérielle : code virtuel et modificateurs tenus. `nil` si inconnue.
    public static func command(hidUsage: Int, uiKeyFlags: Int, down: Bool) -> DesktopCommand? {
        guard let code = macKeyCode(hidUsage: hidUsage) else { return nil }
        return .key(code: code, down: down, mods: modifiers(uiKeyFlags: uiKeyFlags))
    }

    /// Codes virtuels utiles à la barre du clavier logiciel.
    public enum Mac {
        public static let returnKey: UInt16 = 0x24
        public static let tab: UInt16 = 0x30
        public static let space: UInt16 = 0x31
        public static let delete: UInt16 = 0x33
        public static let escape: UInt16 = 0x35
        public static let forwardDelete: UInt16 = 0x75
        public static let leftArrow: UInt16 = 0x7B
        public static let rightArrow: UInt16 = 0x7C
        public static let downArrow: UInt16 = 0x7D
        public static let upArrow: UInt16 = 0x7E
        public static let v: UInt16 = 0x09
    }

    /// Touche (disposition US) qui produit ce caractère, pour les raccourcis du clavier logiciel
    /// avec modificateurs collants (Cmd C, Ctrl A...). Une majuscule ajoute Maj.
    public static func keyForCharacter(_ c: Character) -> (code: UInt16, shift: Bool)? {
        let s = String(c)
        if let code = usCharacters[s] { return (code, false) }
        if let code = usShifted[s] { return (code, true) }
        let lower = s.lowercased()
        if lower != s, let code = usCharacters[lower] { return (code, true) }
        return nil
    }

    // MARK: Tables

    private static let letters: [UInt16] = [
        0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E, // a à m
        0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06, // n à z
    ]
    /// 1 à 9 puis 0.
    private static let digits: [UInt16] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D]

    static let table: [Int: UInt16] = {
        var t: [Int: UInt16] = [:]
        for (i, code) in letters.enumerated() { t[0x04 + i] = code }
        for (i, code) in digits.enumerated() { t[0x1E + i] = code }
        let fixed: [Int: UInt16] = [
            0x28: 0x24, // Return
            0x29: 0x35, // Escape
            0x2A: 0x33, // Backspace (Delete du Mac)
            0x2B: 0x30, // Tab
            0x2C: 0x31, // Espace
            0x2D: 0x1B, // -
            0x2E: 0x18, // =
            0x2F: 0x21, // [
            0x30: 0x1E, // ]
            0x31: 0x2A, // \
            0x32: 0x2A, // # hors US (même position)
            0x33: 0x29, // ;
            0x34: 0x27, // '
            0x35: 0x32, // `
            0x36: 0x2B, // ,
            0x37: 0x2F, // .
            0x38: 0x2C, // /
            0x39: 0x39, // Verr. Maj
            0x3A: 0x7A, 0x3B: 0x78, 0x3C: 0x63, 0x3D: 0x76, // F1 à F4
            0x3E: 0x60, 0x3F: 0x61, 0x40: 0x62, 0x41: 0x64, // F5 à F8
            0x42: 0x65, 0x43: 0x6D, 0x44: 0x67, 0x45: 0x6F, // F9 à F12
            0x49: 0x72, // Insert (Help du Mac)
            0x4A: 0x73, // Home
            0x4B: 0x74, // Page Up
            0x4C: 0x75, // Suppr avant
            0x4D: 0x77, // End
            0x4E: 0x79, // Page Down
            0x4F: 0x7C, // Droite
            0x50: 0x7B, // Gauche
            0x51: 0x7D, // Bas
            0x52: 0x7E, // Haut
            0x53: 0x47, // Verr. Num (Clear du pavé)
            0x54: 0x4B, // pavé /
            0x55: 0x43, // pavé *
            0x56: 0x4E, // pavé -
            0x57: 0x45, // pavé +
            0x58: 0x4C, // pavé Entrée
            0x59: 0x53, 0x5A: 0x54, 0x5B: 0x55, 0x5C: 0x56, 0x5D: 0x57, // pavé 1 à 5
            0x5E: 0x58, 0x5F: 0x59, 0x60: 0x5B, 0x61: 0x5C, 0x62: 0x52, // pavé 6 à 9, 0
            0x63: 0x41, // pavé .
            0x64: 0x0A, // touche ISO (§)
            0x67: 0x51, // pavé =
            0x68: 0x69, 0x69: 0x6B, 0x6A: 0x71, 0x6B: 0x6A, // F13 à F16
            0x6C: 0x40, 0x6D: 0x4F, 0x6E: 0x50, 0x6F: 0x5A, // F17 à F20
            0x75: 0x72, // Help
            0x7F: 0x4A, // Muet
            0x80: 0x48, // Volume +
            0x81: 0x49, // Volume -
            0x85: 0x5F, // virgule du pavé JIS
            0x87: 0x5E, // JIS _
            0x89: 0x5D, // JIS ¥
            0x90: 0x68, // Kana
            0x91: 0x66, // Eisu
            0xE0: 0x3B, // Ctrl gauche
            0xE1: 0x38, // Maj gauche
            0xE2: 0x3A, // Option gauche
            0xE3: 0x37, // Cmd gauche
            0xE4: 0x3E, // Ctrl droit
            0xE5: 0x3C, // Maj droit
            0xE6: 0x3D, // Option droit
            0xE7: 0x36, // Cmd droit
        ]
        t.merge(fixed) { _, new in new }
        return t
    }()

    private static let usCharacters: [String: UInt16] = {
        var m: [String: UInt16] = [:]
        for (i, code) in letters.enumerated() { m[String(UnicodeScalar(UInt8(97 + i)))] = code }
        for (i, d) in ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"].enumerated() { m[d] = digits[i] }
        let punct: [String: UInt16] = [
            "-": 0x1B, "=": 0x18, "[": 0x21, "]": 0x1E, "\\": 0x2A, ";": 0x29, "'": 0x27,
            "`": 0x32, ",": 0x2B, ".": 0x2F, "/": 0x2C, " ": 0x31, "\t": 0x30, "\n": 0x24,
        ]
        m.merge(punct) { _, new in new }
        return m
    }()

    private static let usShifted: [String: UInt16] = [
        "!": 0x12, "@": 0x13, "#": 0x14, "$": 0x15, "%": 0x17, "^": 0x16, "&": 0x1A, "*": 0x1C,
        "(": 0x19, ")": 0x1D, "_": 0x1B, "+": 0x18, "{": 0x21, "}": 0x1E, "|": 0x2A, ":": 0x29,
        "\"": 0x27, "~": 0x32, "<": 0x2B, ">": 0x2F, "?": 0x2C,
    ]
}
