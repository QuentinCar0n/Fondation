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
    /// Main executable path, symlinks resolved.
    public var executablePath: String?

    public init(
        signatureValid: Bool, signingId: String?, verifiedTeamId: String?, executablePath: String?
    ) {
        self.signatureValid = signatureValid
        self.signingId = signingId
        self.verifiedTeamId = verifiedTeamId
        self.executablePath = executablePath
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
public struct DaemonPeerCheck: Sendable {
    private let policy: DaemonPeerPolicy
    private let inspect: @Sendable (ConnectionPeer, DaemonPeerPolicy) -> PeerCode?

    public init(
        policy: DaemonPeerPolicy,
        inspect: @escaping @Sendable (ConnectionPeer, DaemonPeerPolicy) -> PeerCode?
    ) {
        self.policy = policy
        self.inspect = inspect
    }

    /// Refuses every peer (stdio mode, tests).
    public static let refuseAll = DaemonPeerCheck(policy: .refuseAll) { _, _ in nil }

    public func isDaemon(_ peer: ConnectionPeer?) -> Bool {
        guard let peer, policy != .refuseAll else { return false }
        return policy.accepts(inspect(peer, policy))
    }
}
