#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// Command Shift D is a click on the microphone, never on the cross that throws the words away (#20).
@MainActor
struct DictationPillRowTests {
    private final class Pressed { var names: [String] = [] }

    private func event(repeats: Bool = false, window: Int = 0) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window, context: nil, characters: "d", charactersIgnoringModifiers: "d", isARepeat: repeats, keyCode: 2)
    }

    /// The buttons that Command Shift D presses in a window that holds only `view`.
    private func pressed(_ view: (Pressed) -> some View) throws -> [String] {
        let _ = NSApplication.shared
        let pressed = Pressed()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view(pressed))
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.close() }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        _ = window.performKeyEquivalent(with: try #require(event(window: window.windowNumber)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return pressed.names
    }

    private func row(live: Bool, _ pressed: Pressed) -> some View {
        DictationPillRow(live: live) {
            Button("Cancel") { pressed.names.append("cross") }.buttonStyle(.plain)
        } microphone: {
            Button("Dictate") { pressed.names.append("microphone") }.buttonStyle(.plain)
        }
    }

    @Test func theShortcutStartsATake() throws {
        let names = try pressed { row(live: false, $0) }
        #expect(names == ["microphone"])
    }

    @Test func theShortcutEndsATakeAndNeverCancelsIt() throws {
        let names = try pressed { row(live: true, $0) }
        #expect(names == ["microphone"])
    }

    /// The line that lost the words: the shortcut set on the whole row.
    @Test func aShortcutOnTheWholeRowStillGoesToTheMicrophone() throws {
        let names = try pressed { row(live: true, $0).keyboardShortcut("d", modifiers: [.command, .shift]) }
        #expect(names == ["microphone"])
    }

    @Test func aHeldShortcutIsOnePress() {
        #expect(!DictationHeldKey.repeats(event()))
        #expect(DictationHeldKey.repeats(event(repeats: true)))
        #expect(!DictationHeldKey.repeats(nil))
        let click = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                       eventNumber: 0, clickCount: 1, pressure: 0)
        #expect(!DictationHeldKey.repeats(click))
    }
}
#endif
