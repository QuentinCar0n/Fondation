import Darwin
import Dispatch
import Foundation

/// A process as the kernel names it: its pid and its pid version (audit token words 5 and 7).
/// The pid version changes at every exec and for every new process, so a reused pid, or the
/// same pid after an exec, never matches.
public struct ProcessIdentity: Hashable, Sendable {
    public var pid: pid_t
    public var version: UInt32

    public init(pid: pid_t, version: UInt32) {
        self.pid = pid
        self.version = version
    }

    /// `nil` unless `token` has the 8 words of an audit token.
    public init?(token: [UInt32]) {
        guard token.count == 8 else { return nil }
        self.init(pid: pid_t(bitPattern: token[5]), version: token[7])
    }
}

/// Final-fix-2 I1 (maintainer ruling): the daemons the signed Fondation app started itself and
/// registered with `app_register_child` (`AppChildRegistrar`). `DaemonAppChildCheck` serves
/// `imessage_*` to the app's child only when it finds the peer here, registered by its parent.
///
/// In the helper's memory only, never on disk: a restarted helper knows nobody until the app
/// registers again (the app retries, `DaemonHelperRegistration` in the Mac app). An entry is
/// dropped when the child or the app exits (kernel exit watch), when the same app registers
/// again (an app has one daemon), when another registration names the same child pid, and when
/// it is found stale (a pid version changed) at the next registration. At most `capacity`
/// entries: the oldest goes first.
public final class AppChildRegistry: @unchecked Sendable {
    public static let defaultCapacity = 4

    public struct Entry: Sendable, Equatable {
        public var app: ProcessIdentity
        public var child: ProcessIdentity

        public init(app: ProcessIdentity, child: ProcessIdentity) {
            self.app = app
            self.child = child
        }
    }

    /// Watches `pid` and calls the closure once when it exits. Returns the cancel.
    public typealias ExitWatch =
        @Sendable (_ pid: pid_t, _ onExit: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)

    private struct Slot {
        var serial: UInt64
        var entry: Entry
        var cancels: [@Sendable () -> Void]
    }

    private let lock = NSLock()
    private var slots: [Slot] = []
    private var nextSerial: UInt64 = 0
    private let capacity: Int
    private let isCurrent: @Sendable (ProcessIdentity) -> Bool
    private let watch: ExitWatch

    /// `isCurrent`: the pid still runs that pid version. `watch`: the exit watch. A capacity of
    /// 0 keeps nothing.
    public init(
        capacity: Int = AppChildRegistry.defaultCapacity,
        isCurrent: @escaping @Sendable (ProcessIdentity) -> Bool,
        watch: @escaping ExitWatch
    ) {
        self.capacity = max(0, capacity)
        self.isCurrent = isCurrent
        self.watch = watch
    }

    /// Keeps nothing: every lookup answers `nil`.
    public static let none = AppChildRegistry(capacity: 0, isCurrent: { _ in false }) { _, _ in {} }

    /// The real one: pid versions read with `ProcessInfoReader`, exits watched with a dispatch
    /// process source (kqueue `NOTE_EXIT`).
    public static func system(capacity: Int = defaultCapacity) -> AppChildRegistry {
        AppChildRegistry(
            capacity: capacity,
            isCurrent: { id in
                guard let token = ProcessInfoReader.auditToken(of: id.pid) else { return false }
                return ProcessIdentity(token: token) == id
            },
            watch: { pid, onExit in ProcessExitWatch.start(pid: pid, onExit: onExit) })
    }

    /// Records that `app` started `child`. Replaces what `app` registered before and any entry
    /// naming the same child pid; drops stale entries, then the oldest beyond the capacity.
    public func register(app: ProcessIdentity, child: ProcessIdentity) {
        guard capacity > 0 else { return }
        var dropped: [@Sendable () -> Void] = []
        lock.lock()
        let isCurrent = self.isCurrent
        slots.removeAll { slot in
            let gone =
                slot.entry.app == app || slot.entry.child.pid == child.pid
                || !isCurrent(slot.entry.app) || !isCurrent(slot.entry.child)
            if gone { dropped += slot.cancels }
            return gone
        }
        while slots.count >= capacity {
            dropped += slots.removeFirst().cancels
        }
        nextSerial += 1
        let serial = nextSerial
        slots.append(Slot(serial: serial, entry: Entry(app: app, child: child), cancels: []))
        lock.unlock()
        for cancel in dropped { cancel() }

        // Outside the lock: a watch may fire at once (the process already exited).
        let onExit: @Sendable () -> Void = { [weak self] in self?.remove(serial: serial) }
        let cancels = [watch(app.pid, onExit), watch(child.pid, onExit)]
        lock.lock()
        if let i = slots.firstIndex(where: { $0.serial == serial }) {
            slots[i].cancels = cancels
            lock.unlock()
        } else {
            lock.unlock()
            for cancel in cancels { cancel() }
        }
    }

    /// The app process that registered `child`, `nil` when none did.
    public func parent(of child: ProcessIdentity) -> ProcessIdentity? {
        lock.lock()
        defer { lock.unlock() }
        return slots.first { $0.entry.child == child }?.entry.app
    }

    /// Current entries, oldest first.
    public var entries: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return slots.map(\.entry)
    }

    private func remove(serial: UInt64) {
        lock.lock()
        guard let i = slots.firstIndex(where: { $0.serial == serial }) else {
            lock.unlock()
            return
        }
        let slot = slots.remove(at: i)
        lock.unlock()
        for cancel in slot.cancels { cancel() }
    }
}

/// Kernel exit watch on a pid (`DispatchSource.makeProcessSource`, `.exit`).
enum ProcessExitWatch {
    private final class Box: @unchecked Sendable {
        let source: any DispatchSourceProcess
        init(_ source: any DispatchSourceProcess) { self.source = source }
    }

    static func start(pid: pid_t, onExit: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let box = Box(DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility)))
        box.source.setEventHandler {
            onExit()
            box.source.cancel()
        }
        box.source.resume()
        // A pid that is already gone may never fire: the registry also drops stale entries,
        // and every check compares the pid versions anyway.
        return { box.source.cancel() }
    }
}

/// `app_register_child`: the signed Fondation app registers the daemon it just started
/// (`DaemonSupervisor.spawnDaemon` in the Mac app), final-fix-2 I1, maintainer ruling.
///
/// Authenticated by the socket peer's code signature, not by `computer.token`: that token is
/// the daemon's (rewritten at each daemon start, so the app would race the child it just
/// started) and any process of the user can read it, so it would add nothing to this check.
///
/// Registered only when all hold:
/// - the peer still runs the process that connected (pid and pid version of the connection's
///   audit token);
/// - its code, by that audit token, is valid and signed by `policy.teamId` (Apple chain) with
///   one of `policy.signingIds`, is an app bundle, and the kernel's executable of the peer is
///   that bundle's main executable (`Contents/MacOS/`);
/// - the child pid is a child of the peer now, and runs that bundle's `Contents/Helpers/
///   fondationd`; its pid version is read here, by the helper;
/// - afterwards, the child is still the peer's child with the same pid version, and the peer
///   still the same process.
public struct AppChildRegistrar: Sendable {
    public static let tool = "app_register_child"

    public enum Outcome: Sendable, Equatable {
        case registered
        /// The caller is not the signed Fondation app (fixed text `app_only`).
        case notApp
        /// The pid is not that app's own `fondationd` child (fixed text `app_child`).
        case notChild
    }

    public let policy: AppParentPolicy
    private let lookups: ProcessLookups
    public let registry: AppChildRegistry

    public init(policy: AppParentPolicy = .fondationApp, lookups: ProcessLookups, registry: AppChildRegistry) {
        self.policy = policy
        self.lookups = lookups
        self.registry = registry
    }

    /// Registers nothing.
    public static let refuseAll = AppChildRegistrar(lookups: .none, registry: .none)

    /// The real lookups for the Fondation app.
    public static func system(registry: AppChildRegistry) -> AppChildRegistrar {
        AppChildRegistrar(
            policy: .fondationApp, lookups: .system(verifyingTeam: AppParentPolicy.fondationApp.teamId),
            registry: registry)
    }

    /// Blocking (code signing services, kernel lookups): the router runs it on `BlockingWork`.
    public func register(peer: ConnectionPeer?, childPid: pid_t) -> Outcome {
        typealias Check = DaemonAppChildCheck
        guard let peer, peer.pid > 1, Check.isToken(peer.auditToken, of: peer.pid),
            Check.same(lookups.auditToken(peer.pid), peer.auditToken),
            let appId = ProcessIdentity(token: peer.auditToken)
        else { return .notApp }
        let code = lookups.code(peer.auditToken)
        guard policy.accepts(code), let bundle = code?.executablePath.flatMap(DaemonJobCheck.canonical),
            bundle.hasSuffix(".app"),
            let main = code?.mainExecutablePath.flatMap(DaemonJobCheck.canonical),
            main.hasPrefix(bundle + "/Contents/MacOS/"),
            let live = lookups.executablePath(peer.pid).flatMap(DaemonJobCheck.canonical), live == main
        else { return .notApp }

        guard childPid > 1, childPid != peer.pid, lookups.parentPid(childPid) == peer.pid,
            let childToken = lookups.auditToken(childPid), Check.isToken(childToken, of: childPid),
            let childId = ProcessIdentity(token: childToken),
            let expected = DaemonJobCheck.canonical(
                bundle + "/Contents/Helpers/" + DaemonPeerPolicy.daemonExecutableName),
            let childExe = lookups.executablePath(childPid).flatMap(DaemonJobCheck.canonical),
            childExe == expected
        else { return .notChild }

        guard lookups.parentPid(childPid) == peer.pid, Check.same(lookups.auditToken(childPid), childToken),
            Check.same(lookups.auditToken(peer.pid), peer.auditToken)
        else { return .notChild }
        registry.register(app: appId, child: childId)
        return .registered
    }
}
