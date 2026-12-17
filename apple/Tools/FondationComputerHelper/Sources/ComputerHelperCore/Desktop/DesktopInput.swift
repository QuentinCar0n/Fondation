import CoreGraphics
import Foundation

// Remote desktop input, pure part: daemon commands to the events to post. No CGEvent is made
// here (`DesktopInjector` builds and posts them), so the mapping is unit tested.

/// Marker of remote desktop input in `eventSourceUserData` ("FDSK" in ASCII). Not
/// `EventMarker.value`: the input is a person's, so the takeover detector counts it as the
/// user. The consent panel ignores clicks carrying it (a live viewer cannot allow another).
public enum DesktopInputMarker {
    public static let value: Int64 = 0x4644_534B

    public static func isRemote(_ userData: Int64) -> Bool { userData == value }
}

/// One event to post, in global display points (origin top left of the main display).
public enum DesktopSyntheticEvent: Equatable, Sendable {
    case mouse(
        type: CGEventType, at: CGPoint, button: CGMouseButton, clickState: Int64, delta: CGPoint,
        flags: CGEventFlags)
    case key(code: UInt16, down: Bool, flags: CGEventFlags)
    /// Continuous scroll in pixels: `dy` is CG `wheel1`, `dx` is CG `wheel2`.
    case scrollPixels(dx: Int32, dy: Int32, phase: DesktopPhase)
    /// A key event typing `units` (UTF-16) whatever the keyboard layout, no modifier.
    case unicode(units: [UInt16], down: Bool)
}

/// Coordinate mapping between the daemon's normalized coordinates and screen points, and the
/// size the display is captured at.
public enum DesktopGeometry {
    /// `x`, `y` in 0...1 of `display` to a point on it: `x * width + origin`, kept on the
    /// display (the right and bottom edges map to the last point, `maxX - 1`).
    public static func absolutePoint(x: Double, y: Double, in display: CGRect) -> CGPoint {
        let nx = x.isFinite ? min(max(x, 0), 1) : 0
        let ny = y.isFinite ? min(max(y, 0), 1) : 0
        return clamp(
            CGPoint(x: display.minX + nx * display.width, y: display.minY + ny * display.height),
            to: display)
    }

    // Adapted from Jumpspace Host Injector.swift.
    /// `p` kept inside `display`.
    public static func clamp(_ p: CGPoint, to display: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(p.x, display.minX), max(display.minX, display.maxX - 1)),
            y: min(max(p.y, display.minY), max(display.minY, display.maxY - 1)))
    }

    /// Captured size in pixels for a display of `points` at `pixelScale` pixels per point,
    /// scaled by `scale` (0.25 to 1). Both sides even (4:2:0 chroma needs it), at least 16,
    /// and the longest side at most `maxDimension` (aspect kept).
    public static func captureSize(
        points: CGSize, pixelScale: Double, scale: Double, maxDimension: Int
    ) -> (width: Int, height: Int) {
        guard points.width > 0, points.height > 0 else { return (16, 16) }
        let ps = pixelScale.isFinite && pixelScale > 0 ? pixelScale : 1
        let s = scale.isFinite ? min(max(scale, 0.25), 1) : 1
        var w = Double(points.width) * ps * s
        var h = Double(points.height) * ps * s
        let longest = max(w, h)
        let cap = Double(max(16, maxDimension))
        if longest > cap {
            w *= cap / longest
            h *= cap / longest
        }
        func even(_ v: Double) -> Int { max(16, Int(v / 2) * 2) }
        return (even(w), even(h))
    }

    /// Longest side the encoder takes: HEVC 8192, H.264 4096 (hardware encoder limits).
    public static func maxDimension(for codec: DesktopCodec) -> Int {
        codec == .hevc ? 8192 : 4096
    }
}

/// Modifier flags of key events.
public enum DesktopKeys {
    public static func flags(_ mods: [DesktopModifier]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in mods {
            switch mod {
            case .cmd: flags.insert(.maskCommand)
            case .opt: flags.insert(.maskAlternate)
            case .ctrl: flags.insert(.maskControl)
            case .shift: flags.insert(.maskShift)
            case .fn: flags.insert(.maskSecondaryFn)
            }
        }
        return flags
    }

    // Adapted from Jumpspace Host Injector.swift.
    /// Modifier keys by macOS virtual key code, left and right apart.
    public static let modifierKeyFlags: [UInt16: CGEventFlags] = [
        0x38: .maskShift, 0x3C: .maskShift,
        0x3B: .maskControl, 0x3E: .maskControl,
        0x3A: .maskAlternate, 0x3D: .maskAlternate,
        0x37: .maskCommand, 0x36: .maskCommand,
        0x39: .maskAlphaShift,
        0x3F: .maskSecondaryFn,
    ]

    /// The CG scroll phase value (`scrollWheelEventScrollPhase`): began 1, changed 2, ended 4,
    /// none 0.
    public static func scrollPhaseValue(_ phase: DesktopPhase) -> Int64 {
        switch phase {
        case .began: return 1
        case .changed: return 2
        case .ended: return 4
        case .none: return 0
        }
    }

    // Adapted from Jumpspace Host Injector.swift (TypedText).
    /// Text as key events: runs typed as Unicode in chunks of at most 20 UTF-16 units (never
    /// splitting a character), Return, Tab, Backspace and Escape as their keys, other control
    /// characters dropped. Never logged.
    public static func textEvents(_ text: String) -> [DesktopSyntheticEvent] {
        let keyForControl: [Character: UInt16] = [
            "\u{8}": 0x33, "\u{7F}": 0x33, "\t": 0x30, "\n": 0x24, "\r": 0x24, "\r\n": 0x24,
            "\u{1B}": 0x35,
        ]
        var out: [DesktopSyntheticEvent] = []
        var run: [UInt16] = []
        func flush() {
            guard !run.isEmpty else { return }
            out.append(.unicode(units: run, down: true))
            out.append(.unicode(units: run, down: false))
            run = []
        }
        for character in text {
            if let key = keyForControl[character] {
                flush()
                out.append(.key(code: key, down: true, flags: []))
                out.append(.key(code: key, down: false, flags: []))
                continue
            }
            if character.unicodeScalars.allSatisfy({ $0.properties.generalCategory == .control }) {
                continue
            }
            let units = Array(character.utf16)
            if run.count + units.count > 20 { flush() }
            run.append(contentsOf: units)
        }
        flush()
        return out
    }
}

// Adapted from Jumpspace Host Injector.swift (Injector).
/// Turns input commands into events: absolute and relative moves, drags while a button is
/// held, button changes of `pointer_delta`, click counts, scroll, keys with the held modifier
/// keys, text. Not thread safe: one queue owns it (`DesktopInjector`).
public final class DesktopInputPlanner {
    private let cursor: () -> CGPoint
    private let now: () -> TimeInterval
    private let doubleClickInterval: TimeInterval
    private var buttonsDown: [DesktopButton] = []
    private var heldModifierKeys: Set<UInt16> = []
    /// Last position put by this planner, with the time.
    private var position: CGPoint?
    private var positionAt: TimeInterval = 0
    private var lastClick: (button: DesktopButton, at: CGPoint, time: TimeInterval, count: Int64)?

    /// After this long without a move from here, relative moves start again from the real
    /// cursor (the user may have moved the mouse on the Mac).
    public static let positionTrust: TimeInterval = 1

    public init(
        cursor: @escaping () -> CGPoint, now: @escaping () -> TimeInterval,
        doubleClickInterval: TimeInterval = 0.5
    ) {
        self.cursor = cursor
        self.now = now
        self.doubleClickInterval = doubleClickInterval
    }

    /// Events for one input command on `display` (global points). Non input commands give none.
    public func events(for command: DesktopCommand, display: CGRect) -> [DesktopSyntheticEvent] {
        switch command {
        case .pointer(let phase, let x, let y, let button, let clicks):
            let point = DesktopGeometry.absolutePoint(x: x, y: y, in: display)
            switch phase {
            case .move:
                return [move(to: point, delta: .zero)]
            case .down:
                var out: [DesktopSyntheticEvent] = []
                if position != point { out.append(move(to: point, delta: .zero)) }
                out.append(press(button, down: true, at: point, clicks: clicks))
                return out
            case .up:
                var out: [DesktopSyntheticEvent] = []
                if position != point { out.append(move(to: point, delta: .zero)) }
                out.append(press(button, down: false, at: point, clicks: clicks))
                return out
            }
        case .pointerDelta(let dx, let dy, let buttons):
            let from = currentPosition()
            var out: [DesktopSyntheticEvent] = []
            var at = from
            if dx != 0 || dy != 0 {
                at = DesktopGeometry.clamp(CGPoint(x: from.x + dx, y: from.y + dy), to: display)
                out.append(move(to: at, delta: CGPoint(x: dx, y: dy)))
            }
            let wanted = Set(buttons)
            for button in buttonsDown where !wanted.contains(button) {
                out.append(press(button, down: false, at: at, clicks: nil))
            }
            for button in DesktopButton.allCases where wanted.contains(button) && !buttonsDown.contains(button) {
                out.append(press(button, down: true, at: at, clicks: nil))
            }
            return out
        case .scroll(let dx, let dy, let phase):
            return [.scrollPixels(dx: Self.int32(dx), dy: Self.int32(dy), phase: phase)]
        case .key(let code, let down, let mods):
            if DesktopKeys.modifierKeyFlags[code] != nil {
                if down { heldModifierKeys.insert(code) } else { heldModifierKeys.remove(code) }
            }
            return [.key(code: code, down: down, flags: DesktopKeys.flags(mods).union(heldFlags))]
        case .text(let text):
            return DesktopKeys.textEvents(text)
        default:
            return []
        }
    }

    /// Releases every held button and modifier key (session stop, daemon gone), so nothing
    /// stays pressed on the Mac.
    public func releaseAll() -> [DesktopSyntheticEvent] {
        var out: [DesktopSyntheticEvent] = []
        let at = position ?? cursor()
        for button in buttonsDown {
            out.append(press(button, down: false, at: at, clicks: nil))
        }
        for code in heldModifierKeys.sorted() {
            heldModifierKeys.remove(code)
            out.append(.key(code: code, down: false, flags: heldFlags))
        }
        position = nil
        return out
    }

    public var heldButtons: [DesktopButton] { buttonsDown }

    private var heldFlags: CGEventFlags {
        heldModifierKeys.reduce(into: CGEventFlags()) { flags, code in
            if let flag = DesktopKeys.modifierKeyFlags[code] { flags.insert(flag) }
        }
    }

    private func currentPosition() -> CGPoint {
        if let position, now() - positionAt <= Self.positionTrust { return position }
        return cursor()
    }

    private func move(to point: CGPoint, delta: CGPoint) -> DesktopSyntheticEvent {
        position = point
        positionAt = now()
        let (type, button): (CGEventType, CGMouseButton)
        if buttonsDown.contains(.left) {
            (type, button) = (.leftMouseDragged, .left)
        } else if buttonsDown.contains(.right) {
            (type, button) = (.rightMouseDragged, .right)
        } else if buttonsDown.contains(.middle) {
            (type, button) = (.otherMouseDragged, .center)
        } else {
            (type, button) = (.mouseMoved, .left)
        }
        return .mouse(type: type, at: point, button: button, clickState: 0, delta: delta, flags: heldFlags)
    }

    private func press(_ button: DesktopButton, down: Bool, at point: CGPoint, clicks: Int?)
        -> DesktopSyntheticEvent
    {
        let clickState: Int64
        if down {
            if !buttonsDown.contains(button) { buttonsDown.append(button) }
            clickState = nextClickCount(button: button, at: point, given: clicks)
        } else {
            buttonsDown.removeAll { $0 == button }
            if let clicks {
                clickState = Int64(clicks)
            } else if let last = lastClick, last.button == button {
                clickState = last.count
            } else {
                clickState = 1
            }
        }
        position = point
        positionAt = now()
        return .mouse(
            type: Self.buttonType(button, down: down), at: point, button: Self.cgButton(button),
            clickState: clickState, delta: .zero, flags: heldFlags)
    }

    /// A press close in time and place to the previous one of the same button continues the
    /// series (double, triple click), unless the daemon gave the count.
    private func nextClickCount(button: DesktopButton, at point: CGPoint, given: Int?) -> Int64 {
        let t = now()
        var count: Int64 = 1
        if let given {
            count = Int64(given)
        } else if let last = lastClick, last.button == button, t - last.time <= doubleClickInterval,
            abs(last.at.x - point.x) <= 4, abs(last.at.y - point.y) <= 4
        {
            count = min(last.count + 1, 3)
        }
        lastClick = (button, point, t, count)
        return count
    }

    public static func buttonType(_ button: DesktopButton, down: Bool) -> CGEventType {
        switch button {
        case .left: return down ? .leftMouseDown : .leftMouseUp
        case .right: return down ? .rightMouseDown : .rightMouseUp
        case .middle: return down ? .otherMouseDown : .otherMouseUp
        }
    }

    public static func cgButton(_ button: DesktopButton) -> CGMouseButton {
        switch button {
        case .left: return .left
        case .right: return .right
        case .middle: return .center
        }
    }

    static func int32(_ v: Double) -> Int32 {
        guard v.isFinite else { return 0 }
        return Int32(max(Double(Int32.min + 1), min(Double(Int32.max), v.rounded())))
    }
}
