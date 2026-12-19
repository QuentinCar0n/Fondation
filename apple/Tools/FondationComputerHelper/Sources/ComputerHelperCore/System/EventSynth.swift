import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Synchronization

/// Key shortcuts written like `cmd+s`, `cmd+shift+s`, `return`, `ctrl+option+cmd+.`.
/// Modifiers: `cmd`/`command`, `shift`, `ctrl`/`control`, `opt`/`option`/`alt`, `fn`. Case is
/// ignored. An unknown modifier or key gives `nil`.
///
/// Named keys (`return`, `tab`, arrows, F-keys, ...) use their fixed virtual key codes.
/// A printable character goes through the active keyboard layout (`KeyLayout`), so
/// `cmd+a` presses the key that types "a" on AZERTY too (on ANSI positions it would be
/// cmd+Q). A character the layout cannot type is refused. Before the layout was read (or
/// without one), printable characters fall back to their ANSI US positions.
public enum KeyCombo {
    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand,
        "shift": .maskShift,
        "ctrl": .maskControl, "control": .maskControl,
        "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate,
        "fn": .maskSecondaryFn,
    ]

    /// Layout independent keys (`kVK_*` of HIToolbox `Events.h`).
    static let namedKeys: [String: CGKeyCode] = {
        var k: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117, "help": 114,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        let functionKeys: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in functionKeys.enumerated() { k["f\(i + 1)"] = code }
        return k
    }()

    /// ANSI US positions of printable characters (`kVK_ANSI_*`), the fallback layout.
    static let ansiKeys: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "`": 50,
    ]

    /// Parsed with the active layout as last read by `KeyLayout.refresh()`.
    public static func parse(_ s: String) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        parse(s, layout: KeyLayout.table)
    }

    /// `layout` nil: ANSI positions for printable characters.
    static func parse(_ s: String, layout: LayoutTable?) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.last, !name.isEmpty else { return nil }
        var flags: CGEventFlags = []
        for part in parts.dropLast() {
            guard let flag = modifiers[part] else { return nil }
            flags.insert(flag)
        }
        if let code = namedKeys[name] { return (code, flags) }
        // Under cmd, some layouts switch keymap (French gives digits on the number row,
        // "Dvorak - QWERTY ⌘" gives QWERTY): use the key that types `name` with cmd held.
        if let layout, flags.contains(.maskCommand), let code = layout.commandKeys[name] {
            return (code, flags)
        }
        if let layout {
            guard let key = layout.keys[name] else { return nil }
            if key.shift { flags.insert(.maskShift) }
            return (key.keyCode, flags)
        }
        guard let code = ansiKeys[name] else { return nil }
        return (code, flags)
    }

    /// `kVK_ANSI_Q`: where non-Latin layouts (Russian "й") put the Q of shortcuts.
    static let ansiQ: CGKeyCode = 12

    /// A resolved combo that logs out (`cmd+shift+q`, `cmd+opt+shift+q`) or locks the screen
    /// (`ctrl+cmd+q`), judged on the key pressed, never on the character asked for: the key
    /// that types "q" (with cmd, or plain) on `layout`, or the ANSI Q key (`cmd+shift+й` on a
    /// Russian layout). Extra modifiers count too. The power and eject keys have no name
    /// here, so no step can press them.
    static func endsSession(
        _ combo: (keyCode: CGKeyCode, flags: CGEventFlags), layout: LayoutTable?
    ) -> Bool {
        let flags = combo.flags
        guard flags.contains(.maskCommand),
            flags.contains(.maskShift) || flags.contains(.maskControl)
        else { return false }
        var qKeys: Set<CGKeyCode> = [ansiQ]
        if let code = layout?.commandKeys["q"] { qKeys.insert(code) }
        if let key = layout?.keys["q"] { qKeys.insert(key.keyCode) }
        return qKeys.contains(combo.keyCode)
    }

    /// Most steps in one sequence (the daemon refuses longer ones before they get here).
    public static let maxSteps = 8

    /// Several combos separated by spaces (`cmd+a delete`), pressed one after the other.
    /// `nil` if any of them does not parse, or if there are more than `maxSteps`, so nothing
    /// is pressed.
    static func parseSequence(_ s: String) -> [(keyCode: CGKeyCode, flags: CGEventFlags)]? {
        parseSequence(s, layout: KeyLayout.table)
    }

    static func parseSequence(_ s: String, layout: LayoutTable?)
        -> [(keyCode: CGKeyCode, flags: CGEventFlags)]?
    {
        let steps = s.split(whereSeparator: \.isWhitespace)
        guard !steps.isEmpty, steps.count <= maxSteps else { return nil }
        var out: [(keyCode: CGKeyCode, flags: CGEventFlags)] = []
        for step in steps {
            guard let combo = parse(String(step), layout: layout) else { return nil }
            out.append(combo)
        }
        return out
    }
}

/// Key that types a character on a layout.
struct LayoutKey: Sendable, Equatable {
    var keyCode: CGKeyCode
    var shift: Bool
}

/// Modifier state a layout is read with.
enum LayoutModifier: Sendable {
    case none, shift, command
}

/// Reverse table of one keyboard layout: character to the key (and shift) that types it.
struct LayoutTable: Sendable, Equatable {
    var id: String
    var keys: [String: LayoutKey]
    /// Character to the key that types it while cmd is held (no shift), for shortcuts.
    var commandKeys: [String: CGKeyCode] = [:]

    /// Keypad keys (`kVK_ANSI_Keypad*`): left out so digits and signs map to the main row.
    static let keypadCodes: Set<CGKeyCode> = [
        65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92,
    ]

    /// Builds the table from `translate(keyCode, modifier)`, the character a key types. Key
    /// codes 0 to 127, unshifted first: the first key that types a character wins, so a
    /// character reachable without shift never needs it. The cmd state fills
    /// `commandKeys`. Only single printable characters are kept, lowercased the way
    /// `KeyCombo.parse` lowercases its input.
    static func build(id: String, translate: (CGKeyCode, LayoutModifier) -> String?)
        -> LayoutTable
    {
        func name(_ code: CGKeyCode, _ modifier: LayoutModifier) -> String? {
            guard let typed = translate(code, modifier), typed.count == 1,
                let scalar = typed.unicodeScalars.first,
                !CharacterSet.controlCharacters.contains(scalar),
                !CharacterSet.whitespacesAndNewlines.contains(scalar)
            else { return nil }
            return typed.lowercased()
        }
        let codes = (CGKeyCode(0)..<128).filter { !keypadCodes.contains($0) }
        var keys: [String: LayoutKey] = [:]
        for modifier in [LayoutModifier.none, .shift] {
            for code in codes {
                guard let n = name(code, modifier), keys[n] == nil else { continue }
                keys[n] = LayoutKey(keyCode: code, shift: modifier == .shift)
            }
        }
        var commandKeys: [String: CGKeyCode] = [:]
        for code in codes {
            guard let n = name(code, .command), commandKeys[n] == nil else { continue }
            commandKeys[n] = code
        }
        return LayoutTable(id: id, keys: keys, commandKeys: commandKeys)
    }
}

/// The active keyboard layout, read with Text Input Sources and `UCKeyTranslate`. Text
/// Input Sources must be used on the main thread, hence `@MainActor refresh()`. The table is
/// rebuilt only when the input source ID changed; `KeyCombo.parse` reads the last table.
enum KeyLayout {
    private static let current = Mutex<LayoutTable?>(nil)

    static var table: LayoutTable? { current.withLock { $0 } }

    /// Reads the active layout's ID and rebuilds the table if it changed. Without a
    /// Unicode layout (rare input methods), the table is dropped: ANSI positions apply.
    @MainActor
    static func refresh() {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return
        }
        let id = stringProperty(source, kTISPropertyInputSourceID) ?? ""
        if current.withLock({ $0?.id }) == id { return }
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            current.withLock { $0 = nil }
            return
        }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        let kbdType = UInt32(LMGetKbdType())
        let table: LayoutTable? = withExtendedLifetime(data) {
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            return LayoutTable.build(id: id) { code, modifier in
                translate(layout, code: code, modifier: modifier, kbdType: kbdType)
            }
        }
        current.withLock { $0 = table }
    }

    private static func translate(
        _ layout: UnsafePointer<UCKeyboardLayout>, code: CGKeyCode, modifier: LayoutModifier,
        kbdType: UInt32
    ) -> String? {
        var dead: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        let modifiers: UInt32
        switch modifier {
        case .none: modifiers = 0
        case .shift: modifiers = UInt32((shiftKey >> 8) & 0xFF)
        case .command: modifiers = UInt32((cmdKey >> 8) & 0xFF)
        }
        let status = UCKeyTranslate(
            layout, UInt16(code), UInt16(kUCKeyActionDown), modifiers, kbdType,
            OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &length, &chars)
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }

    private static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }
}

/// Builds and posts the helper's own input events. Every event goes through `mark`, which
/// writes `EventMarker.value` into `eventSourceUserData`: the input tap then knows them as
/// the helper's and never counts them as a user takeover. `post` marks again, so no
/// unmarked event can leave this file.
enum EventSynth {
    enum Button: String, Sendable {
        case left, right
    }

    @discardableResult
    static func mark(_ event: CGEvent) -> CGEvent {
        event.setIntegerValueField(.eventSourceUserData, value: EventMarker.value)
        return event
    }

    /// Posts at the HID level, each event marked.
    static func post(_ events: [CGEvent]) {
        for event in events {
            mark(event).post(tap: .cghidEventTap)
        }
    }

    static func mouseMove(to point: CGPoint) -> [CGEvent] {
        mouse(.mouseMoved, at: point, button: .left).map { [$0] } ?? []
    }

    /// Move, then one or two down/up pairs with their click count.
    static func click(at point: CGPoint, button: Button, count: Int) -> [CGEvent] {
        mouseMove(to: point) + clickGroups(at: point, button: button, count: count).flatMap { $0 }
    }

    /// One `[down, up]` group per click (1 or 2), each carrying its click count.
    static func clickGroups(at point: CGPoint, button: Button, count: Int) -> [[CGEvent]] {
        let (downType, upType, mb): (CGEventType, CGEventType, CGMouseButton) =
            button == .left
            ? (.leftMouseDown, .leftMouseUp, .left) : (.rightMouseDown, .rightMouseUp, .right)
        return (1...max(1, min(count, 2))).map { n in
            [downType, upType].compactMap { type in
                guard let e = mouse(type, at: point, button: mb) else { return nil }
                e.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                return e
            }
        }
    }

    static func keyPress(keyCode: CGKeyCode, flags: CGEventFlags) -> [CGEvent] {
        [true, false].compactMap { down in
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down)
            else { return nil }
            e.flags = flags
            return mark(e)
        }
    }

    /// One typed character: Return and Tab as keys, anything else as a Unicode string on a
    /// key event (layout independent).
    static func character(_ ch: Character) -> [CGEvent] {
        switch ch {
        case "\n", "\r", "\r\n": return keyPress(keyCode: 36, flags: [])
        case "\t": return keyPress(keyCode: 48, flags: [])
        default: break
        }
        let units = Array(String(ch).utf16)
        var out: [CGEvent] = []
        // A key event carries at most 20 UTF-16 units.
        var start = 0
        while start < units.count {
            let chunk = Array(units[start..<min(start + 20, units.count)])
            start += 20
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                out.append(mark(e))
            }
        }
        return out
    }

    /// Most lines one `scroll` call moves, each way.
    static let maxScrollLines = 200.0

    /// Move to `point`, then a line scroll (wheel notches, the unit models think in).
    /// Positive `dy` scrolls down (the content moves up), positive `dx` scrolls right.
    static func scroll(at point: CGPoint, dx: Double, dy: Double) -> [CGEvent] {
        var out = mouseMove(to: point)
        let dy = max(-maxScrollLines, min(maxScrollLines, dy))
        let dx = max(-maxScrollLines, min(maxScrollLines, dx))
        if let e = CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
            wheel1: clamp32(-dy), wheel2: clamp32(-dx), wheel3: 0)
        {
            out.append(mark(e))
        }
        return out
    }

    /// Groups of a drag: `[move, down]` at `from`, `steps` dragged positions, `[up]` at `to`.
    /// The caller checks for an interruption between groups and releases the button with
    /// `mouseUp(at:)` if it stops after the first group.
    static func dragSteps(from: CGPoint, to: CGPoint, steps: Int) -> [[CGEvent]] {
        var groups: [[CGEvent]] = []
        groups.append(mouseMove(to: from) + (mouse(.leftMouseDown, at: from, button: .left).map { [$0] } ?? []))
        let n = max(1, steps)
        for i in 1...n {
            let t = CGFloat(i) / CGFloat(n)
            let p = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            groups.append(mouse(.leftMouseDragged, at: p, button: .left).map { [$0] } ?? [])
        }
        groups.append(mouseUp(at: to))
        return groups
    }

    static func mouseUp(at point: CGPoint) -> [CGEvent] {
        mouse(.leftMouseUp, at: point, button: .left).map { [$0] } ?? []
    }

    /// Current pointer position (global points).
    static func pointerLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private static func mouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton)
        -> CGEvent?
    {
        CGEvent(
            mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
            mouseButton: button
        ).map(mark)
    }

    private static func clamp32(_ v: Double) -> Int32 {
        guard v.isFinite else { return 0 }
        return Int32(max(Double(Int32.min), min(Double(Int32.max), v.rounded())))
    }
}
