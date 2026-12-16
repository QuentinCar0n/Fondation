import CoreGraphics
import Foundation

/// Key shortcuts written like `cmd+s`, `cmd+shift+s`, `return`, `ctrl+option+cmd+.`.
/// Modifiers: `cmd`/`command`, `shift`, `ctrl`/`control`, `opt`/`option`/`alt`, `fn`. Case is
/// ignored. An unknown modifier or key gives `nil`.
public enum KeyCombo {
    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand,
        "shift": .maskShift,
        "ctrl": .maskControl, "control": .maskControl,
        "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate,
        "fn": .maskSecondaryFn,
    ]

    /// ANSI virtual key codes (`kVK_*` of HIToolbox `Events.h`).
    static let keys: [String: CGKeyCode] = {
        var k: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
            "m": 46, ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117, "help": 114,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        let functionKeys: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in functionKeys.enumerated() { k["f\(i + 1)"] = code }
        return k
    }()

    public static func parse(_ s: String) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.last, let code = keys[name] else { return nil }
        var flags: CGEventFlags = []
        for part in parts.dropLast() {
            guard let flag = modifiers[part] else { return nil }
            flags.insert(flag)
        }
        return (code, flags)
    }

    /// Several combos separated by spaces (`cmd+a delete`), pressed one after the other.
    /// `nil` if any of them does not parse, so nothing is pressed.
    static func parseSequence(_ s: String) -> [(keyCode: CGKeyCode, flags: CGEventFlags)]? {
        let steps = s.split(whereSeparator: \.isWhitespace)
        guard !steps.isEmpty else { return nil }
        var out: [(keyCode: CGKeyCode, flags: CGEventFlags)] = []
        for step in steps {
            guard let combo = parse(String(step)) else { return nil }
            out.append(combo)
        }
        return out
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

    /// Move to `point`, then a pixel scroll. Positive `dy` scrolls down (the content moves
    /// up), positive `dx` scrolls right.
    static func scroll(at point: CGPoint, dx: Double, dy: Double) -> [CGEvent] {
        var out = mouseMove(to: point)
        if let e = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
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
