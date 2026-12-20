import Darwin
import Foundation

/// The Fondation Mac app, as the parent of its own daemon.
///
/// `teamId`: the team that signs the app (`DEVELOPMENT_TEAM` in
/// `apple/Apps/FondationMac/project.yml`, and the Developer ID of the release). `signingIds`:
/// the app's signing identifiers. Debug and Release builds share `PRODUCT_BUNDLE_IDENTIFIER`
/// `com.ultra.fondation.mac` (one value in project.yml for both configurations), so one
/// identifier covers both.
public struct AppParentPolicy: Sendable, Equatable {
    public var teamId: String
    public var signingIds: Set<String>

    public init(teamId: String, signingIds: Set<String>) {
        self.teamId = teamId
        self.signingIds = signingIds
    }

    public static let fondationApp = AppParentPolicy(
        teamId: "M968YV4J8W", signingIds: ["com.ultra.fondation.mac"])

    /// Valid code, team verified against Apple's chain, one of the identifiers.
    public func accepts(_ code: PeerCode?) -> Bool {
        guard let code, code.signatureValid, DaemonPeerPolicy.isTeamId(teamId),
            code.verifiedTeamId == teamId, let id = code.signingId
        else { return false }
        return signingIds.contains(id)
    }
}

/// What the kernel and the code signing services say about a process. `system` reads the real
/// values; tests give their own.
public struct ProcessLookups: Sendable {
    /// Current parent pid (`proc_pidinfo`, `PROC_PIDTBSDINFO`).
    public var parentPid: @Sendable (pid_t) -> pid_t?
    /// Current audit token of a pid (`task_name_for_pid`, `TASK_AUDIT_TOKEN`): 8 words, word 5
    /// the pid and word 7 the pid version, which changes at every exec and every new process.
    public var auditToken: @Sendable (pid_t) -> [UInt32]?
    /// The code identity of the process with this audit token (`SecCodeCopyGuestWithAttributes`
    /// by audit token, never by pid). `executablePath` is the bundle path for an app.
    public var code: @Sendable ([UInt32]) -> PeerCode?
    /// Executable seen by the kernel (`proc_pidpath`).
    public var executablePath: @Sendable (pid_t) -> String?
    /// Argument vector (`sysctl` `KERN_PROCARGS2`), the program first. `nil` when unreadable.
    public var arguments: @Sendable (pid_t) -> [String]?

    public init(
        parentPid: @escaping @Sendable (pid_t) -> pid_t?,
        auditToken: @escaping @Sendable (pid_t) -> [UInt32]?,
        code: @escaping @Sendable ([UInt32]) -> PeerCode?,
        executablePath: @escaping @Sendable (pid_t) -> String?,
        arguments: @escaping @Sendable (pid_t) -> [String]?
    ) {
        self.parentPid = parentPid
        self.auditToken = auditToken
        self.code = code
        self.executablePath = executablePath
        self.arguments = arguments
    }

    /// Every lookup answers nothing.
    public static let none = ProcessLookups(
        parentPid: { _ in nil }, auditToken: { _ in nil }, code: { _ in nil },
        executablePath: { _ in nil }, arguments: { _ in nil })

    /// The real lookups. `team` is the team the code signing check verifies (Apple chain).
    public static func system(verifyingTeam team: String) -> ProcessLookups {
        ProcessLookups(
            parentPid: { ProcessInfoReader.parentPid(of: $0) },
            auditToken: { ProcessInfoReader.auditToken(of: $0) },
            code: { PeerCodeInspector.inspect(auditToken: $0, verifyingTeam: team) },
            executablePath: { ProcessPath.of(pid: $0) },
            arguments: { ProcessArguments.of(pid: $0) })
    }
}

/// Final review 2, I1 (maintainer ruling): the app's own child daemon, when "Keep reachable" is off
/// and the app starts `fondationd` itself (`DaemonSupervisor.spawnDaemon`, Release builds).
///
/// Accepted only when all hold, looked up at every call (nothing cached but the registry):
/// - the peer pid still runs the process that connected (pid and pid version of its current
///   audit token equal the connection's);
/// - the peer (pid and pid version) is in `registry`, registered by the app process that is its
///   parent now, same pid and same pid version (final-fix-2 I1, maintainer ruling: the app
///   registers the child it spawned with `app_register_child`, `AppChildRegistrar`). A process
///   that merely has the app as its parent (a shell the app started, whose startup file execs
///   `fondationd`; a process that exec'd the app binary after forking the daemon) was never
///   registered, so it is refused;
/// - its parent is valid code signed by `policy.teamId` (Apple chain) with one of
///   `policy.signingIds`, checked by the parent's audit token; the parent's executable is inside
///   that signed bundle (`Contents/MacOS/`);
/// - the peer's executable, seen by the kernel and by its checked signature, is that bundle's
///   `Contents/Helpers/fondationd` (symlinks resolved on both sides);
/// - its arguments (`KERN_PROCARGS2`, refused when unreadable) start with that program and hold
///   one `--data-dir` resolving to `dataDir`; a child started without `--data-dir` (the Debug
///   development daemon) is refused;
/// - afterwards, the peer's parent pid is still the same, the parent and the peer still have
///   the audit tokens (pid version) checked above, and the registration is still there. A parent that died meanwhile makes the
///   peer a child of launchd (parent pid 1), and a pid reused by another process has another
///   pid version: both are refused.
public struct DaemonAppChildCheck: Sendable {
    public let dataDir: String
    public let policy: AppParentPolicy
    private let lookups: ProcessLookups
    /// Children registered by the app (`AppChildRegistrar`), shared with the router.
    public let registry: AppChildRegistry

    public init(
        dataDir: String, policy: AppParentPolicy = .fondationApp, lookups: ProcessLookups,
        registry: AppChildRegistry
    ) {
        self.dataDir = dataDir
        self.policy = policy
        self.lookups = lookups
        self.registry = registry
    }

    /// Refuses every peer (no lookup, a registry that never keeps anything).
    public static let refuseAll = DaemonAppChildCheck(dataDir: "", lookups: .none, registry: .none)

    /// The real lookups for the Fondation app.
    public static func system(dataDir: String, registry: AppChildRegistry) -> DaemonAppChildCheck {
        DaemonAppChildCheck(
            dataDir: dataDir, policy: .fondationApp,
            lookups: .system(verifyingTeam: AppParentPolicy.fondationApp.teamId), registry: registry)
    }

    /// `signedExecutable`: the executable path of the peer's validated signature.
    public func accepts(peer: ConnectionPeer, signedExecutable: String?) -> Bool {
        guard !dataDir.isEmpty, peer.pid > 0, Self.isToken(peer.auditToken, of: peer.pid),
            Self.same(lookups.auditToken(peer.pid), peer.auditToken)
        else { return false }

        // The parent: the signed app, by audit token.
        guard let ppid = lookups.parentPid(peer.pid), ppid > 1, ppid != peer.pid,
            let parentToken = lookups.auditToken(ppid), Self.isToken(parentToken, of: ppid)
        else { return false }
        // Registered by that very parent process (pid and pid version).
        guard let me = ProcessIdentity(token: peer.auditToken),
            let parentId = ProcessIdentity(token: parentToken), registry.parent(of: me) == parentId
        else { return false }
        let parent = lookups.code(parentToken)
        guard policy.accepts(parent), let bundlePath = parent?.executablePath,
            let bundle = DaemonJobCheck.canonical(bundlePath), bundle.hasSuffix(".app"),
            let parentExe = lookups.executablePath(ppid).flatMap(DaemonJobCheck.canonical),
            parentExe.hasPrefix(bundle + "/Contents/MacOS/")
        else { return false }

        // The peer: that bundle's fondationd, on the app's data directory.
        guard
            let expected = DaemonJobCheck.canonical(
                bundle + "/Contents/Helpers/" + DaemonPeerPolicy.daemonExecutableName),
            let live = lookups.executablePath(peer.pid).flatMap(DaemonJobCheck.canonical),
            live == expected,
            let signed = signedExecutable.flatMap(DaemonJobCheck.canonical), signed == expected
        else { return false }
        guard let args = lookups.arguments(peer.pid), let first = args.first,
            DaemonJobCheck.canonical(first) == expected,
            let dir = LaunchdJobInfo.dataDirArgument(in: args), let peerDir = DaemonJobCheck.canonical(dir),
            let wanted = DaemonJobCheck.canonical(dataDir), peerDir == wanted
        else { return false }

        // Nothing changed while we looked: same parent, both processes still the ones checked,
        // still registered.
        guard lookups.parentPid(peer.pid) == ppid, Self.same(lookups.auditToken(ppid), parentToken),
            Self.same(lookups.auditToken(peer.pid), peer.auditToken),
            registry.parent(of: me) == parentId
        else { return false }
        return true
    }

    /// An audit token of 8 words whose pid word is `pid`.
    static func isToken(_ token: [UInt32], of pid: pid_t) -> Bool {
        token.count == 8 && token[5] == UInt32(bitPattern: pid)
    }

    /// Same process: same pid and same pid version.
    static func same(_ a: [UInt32]?, _ b: [UInt32]) -> Bool {
        guard let a, a.count == 8, b.count == 8 else { return false }
        return a[5] == b[5] && a[7] == b[7]
    }
}

/// Kernel facts about a process by pid. Each answer is checked again by the caller (pid
/// version), never trusted alone.
public enum ProcessInfoReader {
    /// `pbi_ppid` of `PROC_PIDTBSDINFO`, `nil` when the process is gone or unreadable.
    public static func parentPid(of pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        guard info.pbi_pid == UInt32(bitPattern: pid) else { return nil }
        return pid_t(bitPattern: info.pbi_ppid)
    }

    /// The audit token of `pid` (`task_name_for_pid`, allowed for a process of the same user,
    /// then `task_info(TASK_AUDIT_TOKEN)`). `nil` when either call fails.
    public static func auditToken(of pid: pid_t) -> [UInt32]? {
        guard pid > 0 else { return nil }
        var name: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, name) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let words = withUnsafeBytes(of: token.val) { Array($0.bindMemory(to: UInt32.self)) }
        return words.count == 8 ? words : nil
    }
}

/// The argument vector of a process (`sysctl` `CTL_KERN`, `KERN_PROCARGS2`, `pid`). The
/// environment that follows the arguments in that buffer is never read.
public enum ProcessArguments {
    /// Longest argument count taken (the daemon has 6).
    static let maxArgc: Int32 = 4096

    public static func of(pid: pid_t) -> [String]? {
        guard pid > 0 else { return nil }
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        var length = buffer.count
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &length, nil, 0) == 0, length <= buffer.count else {
            return nil
        }
        return parse(procargs2: Array(buffer.prefix(length)))
    }

    /// Layout: `argc` (Int32, host order), the exec path, NUL padding, then `argc` NUL
    /// terminated arguments. `nil` when the buffer is shorter than it claims, an argument is
    /// not UTF-8, or `argc` is out of range.
    ///
    /// Known limit (final-fix-2 review, minor 3): an empty argv[0] cannot be told apart from
    /// the padding, so it is skipped with it and the vector comes out shifted by one (its last
    /// element then being the first environment string). Callers never trust the vector alone:
    /// `DaemonAppChildCheck` requires `args[0]` to resolve to the expected `fondationd`, which a
    /// shifted vector (starting with `up` or another word) never does, so it is refused.
    static func parse(procargs2 bytes: [UInt8]) -> [String]? {
        guard bytes.count >= 4 else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: Int32.self) }
        guard argc > 0, argc <= maxArgc else { return nil }
        var i = 4
        // The exec path, then its padding.
        guard let pathEnd = bytes[i...].firstIndex(of: 0) else { return nil }
        i = pathEnd
        while i < bytes.count, bytes[i] == 0 { i += 1 }
        var args: [String] = []
        for _ in 0..<argc {
            guard i < bytes.count, let end = bytes[i...].firstIndex(of: 0),
                let arg = String(bytes: bytes[i..<end], encoding: .utf8)
            else { return nil }
            args.append(arg)
            i = end + 1
        }
        return args
    }
}
