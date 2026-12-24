#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// A mark over the conversation takes the touch beside its thin lines (#16).
@MainActor
struct IconTouchTests {
    private final class Count { var n = 0 }

    /// Number of times the button in the middle of a square of 100 pt acts for a click at `point`.
    private func acts(at point: CGPoint, _ button: (@escaping () -> Void) -> some View) -> Int {
        let count = Count()
        let host = NSHostingView(rootView: ZStack { button { count.n += 1 } }.frame(width: 100, height: 100))
        host.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return -1 }
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return count.n
    }

    private var mark: some View { Image(systemName: "xmark").font(.system(size: 12)).frame(width: 28, height: 28) }

    @Test func aMarkTakesTheTouchInItsWholeSquare() {
        let _ = NSApplication.shared
        let button = { (act: @escaping () -> Void) in Button(action: act) { mark }.iconTouch(28, target: 44) }
        #expect(acts(at: CGPoint(x: 50, y: 50), button) == 1)
        #expect(acts(at: CGPoint(x: 68, y: 32), button) == 1)
        #expect(acts(at: CGPoint(x: 76, y: 50), button) == 0)
    }

    @Test func theSquareTakesNoMoreRoomInItsRow() {
        let size = NSHostingView(rootView: Button {} label: { mark }.iconTouch(28, target: 44)).fittingSize
        #expect(size == CGSize(width: 28, height: 28))
    }
}
#endif
