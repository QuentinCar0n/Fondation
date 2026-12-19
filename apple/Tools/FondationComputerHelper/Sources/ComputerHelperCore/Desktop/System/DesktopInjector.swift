import AppKit
import CoreGraphics
import Foundation

// Adapted from Jumpspace Host Injector.swift (CGEventPoster).
/// Posts remote desktop input with CGEvent at the HID tap (spec 2026-12-16 section 7). Needs
/// Accessibility; macOS drops the events silently without it, so the controller checks
/// `Permissions.accessibility` first and reports `permission_missing`.
///
/// The events carry `DesktopInputMarker.value` in `eventSourceUserData`, not
/// `EventMarker.value`: they are a person's input (from the phone), not a bot's. The takeover
/// detector therefore counts them as the user taking over, and the bot banner's Stop button
/// answers a remote click, which it ignores for the helper's own (bot) events.
///
/// `@unchecked Sendable` justification: not thread safe, `DesktopController` calls it on its
/// serial input queue only.
final class DesktopInjector: @unchecked Sendable {
    static let marker = DesktopInputMarker.value

    private let source = CGEventSource(stateID: .hidSystemState)
    let planner: DesktopInputPlanner

    init() {
        planner = DesktopInputPlanner(
            cursor: { CGEvent(source: nil)?.location ?? .zero },
            now: { ProcessInfo.processInfo.systemUptime },
            doubleClickInterval: NSEvent.doubleClickInterval)
    }

    /// Plans and posts `command` on `display` (global points).
    func apply(_ command: DesktopCommand, display: CGRect) {
        post(planner.events(for: command, display: display))
    }

    /// Releases held buttons and modifier keys.
    func releaseAll() {
        post(planner.releaseAll())
    }

    private func post(_ events: [DesktopSyntheticEvent]) {
        for event in events {
            guard let cg = Self.makeEvent(event, source: source) else { continue }
            cg.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            cg.post(tap: .cghidEventTap)
        }
    }

    /// The CGEvent for `event`, not posted.
    static func makeEvent(_ event: DesktopSyntheticEvent, source: CGEventSource?) -> CGEvent? {
        switch event {
        case let .mouse(type, point, button, clickState, delta, flags):
            let cg = CGEvent(
                mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                mouseButton: button)
            cg?.flags = flags
            cg?.setIntegerValueField(.mouseEventClickState, value: clickState)
            cg?.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x.rounded()))
            cg?.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y.rounded()))
            if button == .center {
                cg?.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            }
            return cg
        case let .key(code, down, flags):
            let cg = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            cg?.flags = flags
            return cg
        case let .scrollPixels(dx, dy, phase):
            let cg = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy,
                wheel2: dx, wheel3: 0)
            cg?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            let phaseValue = DesktopKeys.scrollPhaseValue(phase)
            if phaseValue != 0 {
                cg?.setIntegerValueField(.scrollWheelEventScrollPhase, value: phaseValue)
            }
            return cg
        case let .unicode(units, down):
            let cg = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            cg?.flags = []
            units.withUnsafeBufferPointer { buffer in
                cg?.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            }
            return cg
        }
    }
}
