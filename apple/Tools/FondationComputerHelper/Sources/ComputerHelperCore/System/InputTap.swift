import CoreGraphics
import Foundation
import Synchronization

/// Listen-only event tap on the session (`CGEvent.tapCreate(tap: .cgSessionEventTap,
/// options: .listenOnly)`) for mouse and keyboard events. Each event is reported with its
/// `eventSourceUserData` and the time it was seen; `HelperState.observeUserEvent` then
/// ignores the helper's own events (`EventMarker.value`) and treats the others as the user.
/// The tap never changes nor drops an event. It runs on its own thread and run loop.
///
/// The tap is created only when `CGPreflightListenEventAccess()` says Input Monitoring is
/// granted: creating a keyboard tap without it makes the system prompt, and the helper never
/// prompts. While any app has secure input on (a focused password field), the system hides
/// keyboard events from every tap; mouse takeover still works then.
public final class InputTap: Sendable {
    private let context: TapContext

    public init(onEvent: @escaping @Sendable (Int64, Date) -> Void) {
        context = TapContext(onEvent: onEvent)
    }

    /// Starts the tap. False without Input Monitoring or when the tap cannot be created.
    /// True when already running; false while another `start()` is in progress. Blocks the
    /// caller until the tap thread answers (a few ms; called once at launch).
    public func start() -> Bool {
        let claim: UInt64
        switch context.claimStart() {
        case .running: return true
        case .busy: return false
        case .claimed(let token): claim = token
        }
        guard Permissions.inputMonitoring else {
            context.abandonStart(claim)
            return false
        }
        let ready = DispatchSemaphore(value: 0)
        let ctx = context
        let thread = Thread {
            guard
                let port = CGEvent.tapCreate(
                    tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                    eventsOfInterest: TapContext.mask, callback: inputTapCallback,
                    userInfo: Unmanaged.passUnretained(ctx).toOpaque())
            else {
                ctx.abandonStart(claim)
                ready.signal()
                return
            }
            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
                CFMachPortInvalidate(port)
                ctx.abandonStart(claim)
                ready.signal()
                return
            }
            let loop: CFRunLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            let generation = ctx.attach(TapHandle(port: port, loop: loop), claim: claim)
            ready.signal()
            guard let generation else { return }
            CFRunLoopRun()
            ctx.detach(generation: generation)
        }
        thread.name = "fondation.helper.input-tap"
        thread.start()
        ready.wait()
        return context.isRunning
    }

    public var isRunning: Bool { context.isRunning }

    /// Stops the tap and its thread. Safe to call more than once.
    public func stop() {
        context.shutdown()
    }

    deinit {
        context.shutdown()
    }
}

/// Shared with the C callback through `userInfo`. The CF objects stay inside the lock.
/// The tap's CF objects, created on the tap thread and used from `stop()` and the callback.
///
/// `@unchecked Sendable` justification: every use from another thread is one of the calls
/// CoreFoundation and CoreGraphics document as thread safe: `CFRunLoopStop` (meant to be
/// called from other threads), `CFMachPortInvalidate` and `CGEvent.tapEnable`. Nothing reads
/// or mutates them otherwise, and the handle is only reached through `TapContext.phase`'s
/// `Mutex`. Swift region checking cannot follow these CF objects through the lock.
private struct TapHandle: @unchecked Sendable {
    let port: CFMachPort
    let loop: CFRunLoop
}

private final class TapContext: Sendable {
    enum Claim { case claimed(UInt64), running, busy }

    /// `starting` carries the claim's generation: a start that `shutdown()` overtook cannot
    /// attach to, or abandon, a later start's claim.
    private enum Phase {
        case idle
        case starting(UInt64)
        case running(TapHandle, generation: UInt64)
    }

    let onEvent: @Sendable (Int64, Date) -> Void
    private let phase = Mutex<Phase>(.idle)
    private let generations = Mutex<UInt64>(0)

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

    var isRunning: Bool {
        phase.withLock {
            if case .running = $0 { return true }
            return false
        }
    }

    /// Check and claim in one step, so two callers cannot both create a tap.
    func claimStart() -> Claim {
        let token = generations.withLock { g in
            g += 1
            return g
        }
        return phase.withLock { p in
            switch p {
            case .running: return .running
            case .starting: return .busy
            case .idle:
                p = .starting(token)
                return .claimed(token)
            }
        }
    }

    func abandonStart(_ claim: UInt64) {
        phase.withLock { p in
            if case .starting(let current) = p, current == claim { p = .idle }
        }
    }

    /// The tap's generation (its claim), or nil when `shutdown()` or a later claim came first
    /// (the new tap is then torn down at once).
    func attach(_ handle: TapHandle, claim: UInt64) -> UInt64? {
        phase.withLock { p in
            guard case .starting(let current) = p, current == claim else {
                CGEvent.tapEnable(tap: handle.port, enable: false)
                CFMachPortInvalidate(handle.port)
                return nil
            }
            p = .running(handle, generation: claim)
            return claim
        }
    }

    /// Called by the tap thread once its loop ended: clears the state only if it is still
    /// this tap (a later `start()` may already run another one).
    func detach(generation: UInt64) {
        phase.withLock { p in
            if case .running(_, let current) = p, current == generation { p = .idle }
        }
    }

    /// The system disables a tap that was too slow or after secure input: turn it back on.
    func reenable() {
        phase.withLock { p in
            if case .running(let handle, _) = p { CGEvent.tapEnable(tap: handle.port, enable: true) }
        }
    }

    func shutdown() {
        phase.withLock { p in
            if case .running(let handle, _) = p {
                CGEvent.tapEnable(tap: handle.port, enable: false)
                CFMachPortInvalidate(handle.port)
                CFRunLoopStop(handle.loop)
            }
            p = .idle
        }
    }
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
