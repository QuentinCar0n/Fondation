import Darwin
import Foundation
import Security
import Testing

@testable import ComputerHelperCore

struct DaemonPeerTests {
    static let team = "ABCDE12345"
    static let daemon = PeerCode(
        signatureValid: true, signingId: DaemonPeerPolicy.daemonSigningId, verifiedTeamId: team,
        executablePath: "/Applications/Fondation.app/Contents/Helpers/fondationd")

    @Test func expectationFollowsTheHelpersOwnSignature() {
        #expect(DaemonPeerPolicy.expectation(ownTeamId: Self.team, helperBundlePath: nil)
            == .signed(teamId: Self.team, signingId: DaemonPeerPolicy.daemonSigningId))
        // Ad hoc helper inside Fondation.app: the daemon beside it, by exact path.
        #expect(DaemonPeerPolicy.expectation(
            ownTeamId: nil,
            helperBundlePath: "/Applications/Fondation.app/Contents/Helpers/FondationComputerHelper.app")
            == .path("/Applications/Fondation.app/Contents/Helpers/fondationd"))
        // Helper outside an app (SwiftPM build, ~/.fondation/computer-helper): nobody.
        #expect(DaemonPeerPolicy.expectation(
            ownTeamId: nil, helperBundlePath: "/Users/u/.fondation/computer-helper/FondationComputerHelper.app")
            == .refuseAll)
        #expect(DaemonPeerPolicy.expectation(ownTeamId: nil, helperBundlePath: "/x/.build/debug") == .refuseAll)
        #expect(DaemonPeerPolicy.expectation(ownTeamId: nil, helperBundlePath: nil) == .refuseAll)
        // A malformed team never becomes a requirement.
        #expect(DaemonPeerPolicy.expectation(ownTeamId: "abc\" or true", helperBundlePath: nil) == .refuseAll)
        #expect(DaemonPeerPolicy.isTeamId("M968YV4J8W"))
        #expect(!DaemonPeerPolicy.isTeamId("m968yv4j8w"))
        #expect(!DaemonPeerPolicy.isTeamId("M968YV4J8"))
    }

    @Test func signedPolicyNeedsTeamIdentifierAndValidCode() {
        let policy = DaemonPeerPolicy.signed(teamId: Self.team, signingId: DaemonPeerPolicy.daemonSigningId)
        #expect(policy.accepts(Self.daemon))
        var other = Self.daemon
        other.verifiedTeamId = "ZZZZZ99999"
        #expect(!policy.accepts(other))
        other = Self.daemon
        other.verifiedTeamId = nil  // claimed team not chained to Apple
        #expect(!policy.accepts(other))
        other = Self.daemon
        other.signingId = "FondationComputerHelper"  // same team, other program
        #expect(!policy.accepts(other))
        other = Self.daemon
        other.signingId = "fondationd-555549446600ae56e25432a3bb758a6b9c715260"  // codesign's default
        #expect(!policy.accepts(other))
        other = Self.daemon
        other.signatureValid = false  // patched in memory or on disk
        #expect(!policy.accepts(other))
        #expect(!policy.accepts(nil))
        // A copy of bash at the daemon's path, unsigned by the team.
        #expect(!policy.accepts(PeerCode(
            signatureValid: true, signingId: "com.apple.bash", verifiedTeamId: nil,
            executablePath: Self.daemon.executablePath)))
    }

    /// The release script signs fondationd with the identifier the helper expects, and checks
    /// it after signing (re-review: codesign's default would be `fondationd-<hash>`).
    @Test func releaseScriptSignsTheDaemonWithTheExpectedIdentifier() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(
            contentsOf: root.appendingPathComponent("scripts/release/sign-mac-app.sh"), encoding: .utf8)
        #expect(script.contains("DAEMON_ID=\"\(DaemonPeerPolicy.daemonSigningId)\"\n"))
        #expect(script.contains("sign --identifier \"$DAEMON_ID\" \"$APP/Contents/Helpers/fondationd\""))
        #expect(script.contains("[ \"$GOT_ID\" != \"$DAEMON_ID\" ]"))
        #expect(DaemonPeerPolicy.daemonSigningId.hasPrefix("com.ultra.fondation."))
    }

    @Test func pathPolicyNeedsTheExactExecutable() {
        let policy = DaemonPeerPolicy.path("/A/Fondation.app/Contents/Helpers/fondationd")
        let adhoc = PeerCode(
            signatureValid: true, signingId: DaemonPeerPolicy.daemonSigningId, verifiedTeamId: nil,
            executablePath: "/A/Fondation.app/Contents/Helpers/fondationd")
        #expect(policy.accepts(adhoc))
        for path in ["/A/Fondation.app/Contents/Helpers/fondationd2", "/tmp/fondationd", "/bin/bash", ""] {
            var p = adhoc
            p.executablePath = path
            #expect(!policy.accepts(p), "\(path)")
        }
        var noPath = adhoc
        noPath.executablePath = nil
        #expect(!policy.accepts(noPath))
        var broken = adhoc
        broken.signatureValid = false
        #expect(!policy.accepts(broken))
        #expect(!DaemonPeerPolicy.refuseAll.accepts(adhoc))
    }

    @Test func checkUsesTheInspectorOnlyForARealPeer() {
        let peer = ConnectionPeer(pid: 10, auditToken: Array(repeating: 0, count: 8))
        let check = DaemonPeerCheck(policy: .signed(teamId: Self.team, signingId: DaemonPeerPolicy.daemonSigningId)) { p, _ in
            p.pid == 10 ? Self.daemon : nil
        }
        #expect(check.isDaemon(peer))
        #expect(!check.isDaemon(ConnectionPeer(pid: 11, auditToken: peer.auditToken)))
        #expect(!check.isDaemon(nil))
        #expect(!DaemonPeerCheck.refuseAll.isDaemon(peer))
        let never = DaemonPeerCheck(policy: .refuseAll) { _, _ in
            Issue.record("inspector called under refuseAll")
            return Self.daemon
        }
        #expect(!never.isDaemon(peer))
    }

    /// Final review I2: the peer must also be the pid holding the app daemon's `daemon.lock`.
    @Test func lockHolderMustBeThePeer() {
        let peer = ConnectionPeer(pid: 10, auditToken: Array(repeating: 0, count: 8))
        let policy = DaemonPeerPolicy.signed(teamId: Self.team, signingId: DaemonPeerPolicy.daemonSigningId)
        func check(_ holder: pid_t?) -> DaemonPeerCheck {
            DaemonPeerCheck(policy: policy, lockHolder: { holder }) { _, _ in Self.daemon }
        }
        #expect(check(10).holdsDaemonLock(peer))
        #expect(!check(11).holdsDaemonLock(peer))
        #expect(!check(nil).holdsDaemonLock(peer))
        #expect(!check(10).holdsDaemonLock(nil))
        // Default lookup: nobody holds it.
        #expect(!DaemonPeerCheck(policy: policy) { _, _ in Self.daemon }.holdsDaemonLock(peer))
        // refuseAll never asks.
        let never = DaemonPeerCheck(policy: .refuseAll, lockHolder: {
            Issue.record("lock looked up under refuseAll")
            return 10
        }) { _, _ in nil }
        #expect(!never.holdsDaemonLock(peer))
    }

    /// The real `F_GETLK` lookup: missing file, unlocked file, symlink, hard link and directory
    /// give no holder; a lock held by another process gives that process's pid.
    @Test func daemonLockFileHolder() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("daemon-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("daemon.lock").path
        #expect(DaemonLockFile.holder(path: lock) == nil)
        FileManager.default.createFile(atPath: lock, contents: Data())
        #expect(DaemonLockFile.holder(path: lock) == nil)
        #expect(DaemonLockFile.holder(path: dir.path) == nil)

        // Another process takes the POSIX write lock (perl: struct flock of Darwin is
        // l_start, l_len (off_t), l_pid (int32), l_type, l_whence (int16)).
        let perl = "/usr/bin/perl"
        guard FileManager.default.isExecutableFile(atPath: perl) else { return }
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: perl)
        holder.arguments = [
            "-e",
            #"use Fcntl; open(F, "+<", $ARGV[0]) or die; fcntl(F, F_SETLK, pack("qqlss", 0, 0, 0, F_WRLCK, SEEK_SET)) or die "lock: $!"; $| = 1; print "held\n"; <STDIN>;"#,
            lock,
        ]
        let input = Pipe()
        let output = Pipe()
        holder.standardInput = input
        holder.standardOutput = output
        try holder.run()
        defer {
            try? input.fileHandleForWriting.close()
            holder.waitUntilExit()
        }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        try #require(line.hasPrefix("held"))
        #expect(DaemonLockFile.holder(path: lock) == holder.processIdentifier)

        // Through a symlink or a second name: refused even though the file is locked.
        let link = dir.appendingPathComponent("link.lock").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: lock)
        #expect(DaemonLockFile.holder(path: link) == nil)
        let hard = dir.appendingPathComponent("hard.lock").path
        try FileManager.default.linkItem(atPath: lock, toPath: hard)
        #expect(DaemonLockFile.holder(path: hard) == nil)
        #expect(DaemonLockFile.holder(path: lock) == nil)
    }

    /// The kernel's view of a real connection: this test process, by pid and audit token.
    @Test func socketPeerIsReadFromTheKernel() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let peer = try #require(ConnectionPeer.of(socket: fds[0]))
        #expect(peer.pid == getpid())
        #expect(peer.auditToken.count == 8)
        #expect(ConnectionPeer.of(socket: -1) == nil)
    }

    /// The real inspector on this test process: path and validity come from the code signing
    /// services by audit token; a path policy on that exact path accepts, any other refuses,
    /// and a team policy refuses (the test runner is not signed by a team).
    @Test func realInspectorMatchesThisProcess() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let peer = try #require(ConnectionPeer.of(socket: fds[0]))
        let code = try #require(PeerCodeInspector.inspect(peer, policy: .refuseAll))
        let own = try #require(Self.ownPath())
        #expect(code.executablePath == own)
        #expect(code.verifiedTeamId == nil)
        let byPath = DaemonPeerCheck(policy: .path(own)) { p, pol in PeerCodeInspector.inspect(p, policy: pol) }
        #expect(byPath.isDaemon(peer) == code.signatureValid)
        let wrong = DaemonPeerCheck(policy: .path(own + "x")) { p, pol in PeerCodeInspector.inspect(p, policy: pol) }
        #expect(!wrong.isDaemon(peer))
        let team = DaemonPeerCheck(policy: .signed(teamId: Self.team, signingId: DaemonPeerPolicy.daemonSigningId)) { p, pol in
            PeerCodeInspector.inspect(p, policy: pol)
        }
        #expect(!team.isDaemon(peer))
        // A forged token (wrong pid version) finds no code.
        var forged = peer
        forged.auditToken[7] &+= 1
        #expect(PeerCodeInspector.inspect(forged, policy: .refuseAll) == nil)
    }

    /// The socket server hands each line its connection's peer.
    @Test func serverPassesThePeerToTheHandler() async throws {
        let path = shortSocketDir() + "/p.sock"
        let server = try UnixLineServer(path: path, peerHandler: { line, peer in
            "\(line):\(peer?.pid ?? -1)"
        })
        let serving = Task.detached { await server.run() }
        defer {
            server.stop()
            serving.cancel()
        }
        let reply = try await Task.detached { try UnixSocket.exchange(path: path, line: "hi") }.value
        #expect(reply == "hi:\(getpid())")
    }

    static func ownPath() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        var s: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &s) == errSecSuccess, let s else { return nil }
        var url: CFURL?
        guard SecCodeCopyPath(s, [], &url) == errSecSuccess, let url else { return nil }
        return (url as URL).resolvingSymlinksInPath().path
    }
}
