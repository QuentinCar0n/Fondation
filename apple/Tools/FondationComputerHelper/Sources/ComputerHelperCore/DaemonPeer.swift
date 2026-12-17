import Darwin
import Foundation

/// The process at the other end of one socket connection, as the kernel recorded it when that
/// process called `connect` (`LOCAL_PEERPID`, `LOCAL_PEERTOKEN` on `SOL_LOCAL`).
///
/// The audit token carries the pid version, which changes at every `exec`: a process that
/// connects, writes a request, then execs the daemon binary no longer matches its token, so
/// the code lookup by token fails instead of finding the daemon.
public struct ConnectionPeer: Sendable, Equatable {
    public var pid: pid_t
    /// `audit_token_t.val`, 8 words.
    public var auditToken: [UInt32]

    public init(pid: pid_t, auditToken: [UInt32]) {
        self.pid = pid
        self.auditToken = auditToken
    }

    /// Reads the peer of a connected Unix socket. `nil` if the kernel does not say.
    public static func of(socket fd: Int32) -> ConnectionPeer? {
        var pid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen) == 0, pid > 0 else {
            return nil
        }
        var token = audit_token_t()
        var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLen) == 0,
            tokenLen == socklen_t(MemoryLayout<audit_token_t>.size)
        else { return nil }
        let words = withUnsafeBytes(of: token.val) { Array($0.bindMemory(to: UInt32.self)) }
        return ConnectionPeer(pid: pid, auditToken: words)
    }
}

/// What the code signing services say about a peer process. Built by `PeerCodeInspector`
/// (System) or by a test.
public struct PeerCode: Sendable, Equatable {
    /// The running code still matches its signature (`SecCodeCheckValidity`).
    public var signatureValid: Bool
    /// Signing identifier (`kSecCodeInfoIdentifier`).
    public var signingId: String?
    /// Team identifier, set only when the signature chains to Apple and the leaf certificate's
    /// OU is this team (a self-signed certificate can claim any team in its code directory).
    public var verifiedTeamId: String?
    /// Path of the signed code, symlinks resolved: the bundle for an app, the file otherwise.
    public var executablePath: String?
    /// The main executable of the signed code (`kSecCodeInfoMainExecutable`), symlinks
    /// resolved: `<bundle>/Contents/MacOS/<name>` for an app.
    public var mainExecutablePath: String?

    public init(
        signatureValid: Bool, signingId: String?, verifiedTeamId: String?, executablePath: String?,
        mainExecutablePath: String? = nil
    ) {
        self.signatureValid = signatureValid
        self.signingId = signingId
        self.verifiedTeamId = verifiedTeamId
        self.executablePath = executablePath
        self.mainExecutablePath = mainExecutablePath
    }
}

/// Who may send the `imessage_*` requests: only the Fondation daemon (`fondationd`).
///
/// - Signed helper (Developer ID): the peer must be valid code signed by the helper's own
///   team, with the identifier `daemonSigningId` (given by `scripts/release/sign-mac-app.sh`).
/// - Unsigned or ad hoc helper (no team): the peer's executable must be exactly the
///   `fondationd` beside the helper app (`Fondation.app/Contents/Helpers/`).
/// - Anything else (helper outside an app, unknown peer): refused.
public enum DaemonPeerPolicy: Sendable, Equatable {
    case signed(teamId: String, signingId: String)
    case path(String)
    case refuseAll

    /// `DAEMON_ID` in `scripts/release/sign-mac-app.sh`, which signs fondationd with
    /// `--identifier` and fails the release if the identifier differs (fondationd has no
    /// embedded Info.plist: without it codesign would name it `fondationd-<hash>`).
    public static let daemonSigningId = "com.ultra.fondation.fondationd"
    public static let daemonExecutableName = "fondationd"

    /// The expectation of a helper with team `ownTeamId` whose bundle is at `helperBundlePath`.
    public static func expectation(ownTeamId: String?, helperBundlePath: String?) -> DaemonPeerPolicy {
        if let team = ownTeamId, isTeamId(team) {
            return .signed(teamId: team, signingId: daemonSigningId)
        }
        guard let bundle = helperBundlePath, bundle.hasSuffix(".app") else { return .refuseAll }
        let helpers = URL(fileURLWithPath: bundle).deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers",
            helpers.deletingLastPathComponent().lastPathComponent == "Contents"
        else { return .refuseAll }
        let daemon = helpers.appendingPathComponent(daemonExecutableName).resolvingSymlinksInPath()
        return .path(daemon.path)
    }

    /// Apple team identifiers: 10 upper case letters or digits.
    public static func isTeamId(_ s: String) -> Bool {
        s.utf8.count == 10 && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) }
    }

    public func accepts(_ peer: PeerCode?) -> Bool {
        guard let peer, peer.signatureValid else { return false }
        switch self {
        case .signed(let team, let signingId):
            return peer.verifiedTeamId == team && peer.signingId == signingId
        case .path(let expected):
            return peer.executablePath == expected
        case .refuseAll:
            return false
        }
    }
}

/// Decides whether a connection comes from the daemon. `nil` peer (stdio transport, or the
/// kernel gave nothing): never the daemon.
///
/// Three checks, all needed for `imessage_*`:
/// - `isDaemon`: the peer's code is the signed `fondationd` (`DaemonPeerPolicy`).
/// - `holdsDaemonLock`: the peer is the process holding the POSIX write lock on the app's
///   `<Application Support>/Fondation/daemon.lock` (`lockHolder`, `DaemonLockFile.holder`).
/// - `isAppDaemon`: the peer is the app's daemon, in one of two ways, both on the app's data
///   directory: the process of the launchd job `com.ultra.fondation.daemon` in `gui/<uid>`
///   running an app's `fondationd` ("Keep reachable" on, `DaemonJobCheck`), or the child the
///   signed Fondation app started from its own bundle and registered with the helper
///   ("Keep reachable" off, `DaemonAppChildCheck`, `AppChildRegistrar`). The signature check
///   is required again for both.
///
/// Any `fondationd` passes the first check, including one a bot shell started on another data
/// directory with symlinks to `computer.sock` and `computer.token` (final review I2). The lock
/// alone can be beaten by renaming that second daemon's locked `daemon.lock` over the real one
/// (review of d102bf9, I1). The third check closes that rename for the cases a file cannot
/// change: the launchd job, and a child the app registered itself.
///
/// Being a child of the app is not enough on its own (final-fix-2 review, I1): a process of
/// the user can become one, by exec'ing the app binary after forking a `fondationd`, or through
/// a shell startup file (`~/.zshenv`) read by a shell the app starts. The app child branch
/// therefore also requires that the app process registered this very child (pid and pid
/// version) right after spawning it (`AppChildRegistrar`); a child it did not spawn as its
/// daemon is never registered.
///
/// What remains, the same-user limit: a process of the user can still boot out or replace the
/// launchd job, kill the daemon, or launch a second instance of the signed app with an
/// environment of its choice, whose own spawned daemon (genuine signed `fondationd` code) the
/// app then registers, after renaming `daemon.lock` aside. Each of these is visible (the
/// app's daemon stops, or a second Fondation appears) and runs only signed Fondation code.
public struct DaemonPeerCheck: Sendable {
    private let policy: DaemonPeerPolicy
    private let inspect: @Sendable (ConnectionPeer, DaemonPeerPolicy) -> PeerCode?
    private let lockHolder: @Sendable () -> pid_t?
    private let daemonJob: DaemonJobCheck
    private let appChild: DaemonAppChildCheck

    /// `lockHolder`: the pid holding the POSIX lock on the app daemon's `daemon.lock`, `nil`
    /// when nobody does or the file cannot be checked. `daemonJob`: the launchd job check.
    /// `appChild`: the app's own child daemon check. Every default refuses every peer.
    public init(
        policy: DaemonPeerPolicy,
        lockHolder: @escaping @Sendable () -> pid_t? = { nil },
        daemonJob: DaemonJobCheck = .refuseAll,
        appChild: DaemonAppChildCheck = .refuseAll,
        inspect: @escaping @Sendable (ConnectionPeer, DaemonPeerPolicy) -> PeerCode?
    ) {
        self.policy = policy
        self.inspect = inspect
        self.lockHolder = lockHolder
        self.daemonJob = daemonJob
        self.appChild = appChild
    }

    /// Refuses every peer (stdio mode, tests).
    public static let refuseAll = DaemonPeerCheck(policy: .refuseAll) { _, _ in nil }

    public func isDaemon(_ peer: ConnectionPeer?) -> Bool {
        guard let peer, policy != .refuseAll else { return false }
        return policy.accepts(inspect(peer, policy))
    }

    /// The peer pid is the holder of the app daemon's lock. Looked up at every call: the daemon
    /// restarts with a new pid.
    public func holdsDaemonLock(_ peer: ConnectionPeer?) -> Bool {
        guard let peer, policy != .refuseAll, let holder = lockHolder() else { return false }
        return holder == peer.pid
    }

    /// The peer, with a valid signature matching the policy, is the app's daemon: the child
    /// the signed app started from its bundle (`DaemonAppChildCheck`, system calls only), or
    /// else the running process of the launchd job (`DaemonJobCheck`, runs `launchctl`).
    /// Looked up at every call. Blocking: the router calls it off the concurrency pool.
    public func isAppDaemon(_ peer: ConnectionPeer?) -> Bool {
        guard let peer, policy != .refuseAll else { return false }
        let code = inspect(peer, policy)
        guard policy.accepts(code) else { return false }
        if appChild.accepts(peer: peer, signedExecutable: code?.executablePath) { return true }
        return daemonJob.accepts(peerPid: peer.pid, signedExecutable: code?.executablePath)
    }
}

/// `daemon.lock` of the app's daemon: `fondationd up` keeps a POSIX write lock (`F_SETLK`,
/// whole file) on it for its lifetime (`crates/fondationd/src/data_dir_lock.rs`).
public enum DaemonLockFile {
    public static let fileName = "daemon.lock"

    /// `F_GETLK` on `path`: the pid of the process holding a POSIX lock on it, `nil` when
    /// nobody does, or when the path is missing, a symlink (`O_NOFOLLOW`), not a regular file,
    /// or has another name (a hard link). Opening and closing the file here never releases a
    /// lock of another process.
    public static func holder(path: String) -> pid_t? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
            return nil
        }
        var fl = flock()
        fl.l_type = Int16(F_WRLCK)
        fl.l_whence = Int16(SEEK_SET)
        fl.l_start = 0
        fl.l_len = 0
        guard fcntl(fd, F_GETLK, &fl) == 0, fl.l_type != Int16(F_UNLCK), fl.l_pid > 0 else {
            return nil
        }
        return fl.l_pid
    }
}
