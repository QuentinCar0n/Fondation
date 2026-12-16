import CoreGraphics
import Foundation
import Synchronization

/// Listen-only event tap on the session (`CGEvent.tapCreate(tap: .cgSessionEventTap,
/// options: .listenOnly)`) for mouse and keyboard events. Each event is reported with its
/// `eventSourceUserData` and the time it was seen; `HelperState.observeUserEvent` then
/// ignores the helper's own events (`EventMarker.value`) and treats the others as the user.
/// The tap never changes nor drops an event. It runs on its own thread and run loop.
public final class InputTap: Sendable {
    private let context: TapContext

    public init(onEvent: @escaping @Sendable (Int64, Date) -> Void) {
        context = TapContext(onEvent: onEvent)
    }

    /// Starts the tap. False when it cannot be created (no Accessibility or Input Monitoring
    /// permission). Calling it again while running returns true.
    public func start() -> Bool {
        if context.running { return true }
        let ready = DispatchSemaphore(value: 0)
        let started = StartFlag()
        let ctx = context
        let thread = Thread {
            guard
                let port = CGEvent.tapCreate(
                    tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                    eventsOfInterest: TapContext.mask, callback: inputTapCallback,
                    userInfo: Unmanaged.passUnretained(ctx).toOpaque())
            else {
                ready.signal()
                return
            }
            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0),
                let loop = CFRunLoopGetCurrent()
            else {
                CFMachPortInvalidate(port)
                ready.signal()
                return
            }
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            ctx.attach(port: port, loop: loop)
            started.set()
            ready.signal()
            CFRunLoopRun()
            ctx.detach()
        }
        thread.name = "fondation.helper.input-tap"
        thread.start()
        ready.wait()
        return started.value
    }

    /// Stops the tap and its thread. Safe to call more than once.
    public func stop() {
        context.shutdown()
    }

    deinit {
        context.shutdown()
    }
}

/// Shared with the C callback through `userInfo`.
private final class TapContext: Sendable {
    let onEvent: @Sendable (Int64, Date) -> Void
    private let state = Mutex<(port: CFMachPort?, loop: CFRunLoop?)>((nil, nil))

    static let mask: CGEventMask = {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
    }()

    init(onEvent: @escaping @Sendable (Int64, Date) -> Void) {
        self.onEvent = onEvent
    }

    var running: Bool { state.withLock { $0.port != nil } }

    func attach(port: CFMachPort, loop: CFRunLoop) {
        state.withLock { $0 = (port, loop) }
    }

    func detach() {
        state.withLock { $0 = (nil, nil) }
    }

    /// The system disables a tap that was too slow or after secure input: turn it back on.
    /// The CF objects stay inside the lock (they are not `Sendable`).
    func reenable() {
        state.withLock { s in
            if let port = s.port { CGEvent.tapEnable(tap: port, enable: true) }
        }
    }

    func shutdown() {
        state.withLock { s in
            if let port = s.port {
                CGEvent.tapEnable(tap: port, enable: false)
                CFMachPortInvalidate(port)
            }
            if let loop = s.loop { CFRunLoopStop(loop) }
            s = (nil, nil)
        }
    }
}

private final class StartFlag: Sendable {
    private let flag = Mutex(false)
    func set() { flag.withLock { $0 = true } }
    var value: Bool { flag.withLock { $0 } }
}

private func inputTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let ctx = Unmanaged<TapContext>.fromOpaque(refcon).takeUnretainedValue()
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        ctx.reenable()
    default:
        ctx.onEvent(event.getIntegerValueField(.eventSourceUserData), Date())
    }
    return Unmanaged.passUnretained(event)
}
