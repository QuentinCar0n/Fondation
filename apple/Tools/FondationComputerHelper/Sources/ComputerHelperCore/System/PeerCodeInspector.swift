import Foundation
import Security

/// Reads the code identity of a socket peer with the code signing services, by audit token
/// (never by pid alone, so a pid reused or a process that exec'd after `connect` does not
/// match).
public enum PeerCodeInspector {
    public static func inspect(_ peer: ConnectionPeer, policy: DaemonPeerPolicy) -> PeerCode? {
        var team: String?
        if case .signed(let expected, _) = policy { team = expected }
        return inspect(auditToken: peer.auditToken, verifyingTeam: team)
    }

    /// The code identity of the process with `auditToken`. `verifiedTeamId` is set only when
    /// `team` is given, the code claims it and its leaf certificate (Apple chain) has it as OU.
    /// `executablePath` is the bundle path for bundled code (an app), the file otherwise.
    public static func inspect(auditToken: [UInt32], verifyingTeam team: String?) -> PeerCode? {
        guard auditToken.count == 8 else { return nil }
        let tokenData = auditToken.withUnsafeBytes { Data($0) }
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
            let code = guest
        else { return nil }

        let valid = SecCodeCheckValidity(code, [], nil) == errSecSuccess
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        _ = SecCodeCopySigningInformation(staticCode, flags, &infoRef)
        let info = (infoRef as? [String: Any]) ?? [:]
        let signingId = info[kSecCodeInfoIdentifier as String] as? String
        let claimedTeam = info[kSecCodeInfoTeamIdentifier as String] as? String

        var verifiedTeam: String?
        if let team, claimedTeam == team, DaemonPeerPolicy.isTeamId(team),
            satisfies(code, "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"")
        {
            verifiedTeam = team
        }

        var url: CFURL?
        var path: String?
        if SecCodeCopyPath(staticCode, [], &url) == errSecSuccess, let url {
            path = (url as URL).resolvingSymlinksInPath().path
        }
        let main = (info[kSecCodeInfoMainExecutable as String] as? URL)?.resolvingSymlinksInPath().path
        return PeerCode(
            signatureValid: valid, signingId: signingId, verifiedTeamId: verifiedTeam,
            executablePath: path, mainExecutablePath: main)
    }

    /// The helper's own team identifier, `nil` when it is unsigned or signed ad hoc.
    public static func ownTeamId() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var infoRef: CFDictionary?
        guard
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef)
                == errSecSuccess
        else { return nil }
        return (infoRef as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// The check the app wires for the socket transport. `daemonLockPath`: the app daemon's
    /// `daemon.lock` (`HelperLaunch.daemonLockPath`). `daemonDataDir`: the app daemon's data
    /// directory (`HelperLaunch.computerDir`), which its launchd job, or the app's own child
    /// daemon, must name. `registry`: the children the app registered (`AppChildRegistrar`,
    /// the same instance the router registers into).
    public static func daemonCheck(
        helperBundlePath: String?, daemonLockPath: String, daemonDataDir: String,
        registry: AppChildRegistry
    ) -> DaemonPeerCheck {
        let policy = DaemonPeerPolicy.expectation(
            ownTeamId: ownTeamId(), helperBundlePath: helperBundlePath)
        return DaemonPeerCheck(
            policy: policy, lockHolder: { DaemonLockFile.holder(path: daemonLockPath) },
            daemonJob: .system(dataDir: daemonDataDir),
            appChild: .system(dataDir: daemonDataDir, registry: registry)
        ) { peer, policy in inspect(peer, policy: policy) }
    }

    private static func satisfies(_ code: SecCode, _ requirementText: String) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
            == errSecSuccess, let requirement
        else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
