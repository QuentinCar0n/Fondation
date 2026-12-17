import Darwin
import Foundation
import Testing

@testable import ComputerHelperCore

/// A fake signed app on disk (`<tmp>/Fondation.app` with `Contents/MacOS/Fondation` and
/// `Contents/Helpers/fondationd`), its data directory, and lookups describing a child daemon
/// (pid 4242) of the app (pid 900). Each field can be changed to build a refusal.
struct AppChildScenario: Sendable {
    static let team = "ABCDE12345"
    static let appId = "com.ultra.fondation.mac"
    static let policy = AppParentPolicy(teamId: team, signingIds: [appId])

    let root: String
    let bundle: String
    let daemon: String
    let dataDir: String
    let otherDir: String

    var peerPid: pid_t = 4242
    var parentPid: pid_t = 900
    /// What `parentPid(peer)` answers at the first and at the second call.
    var parentAnswers: [pid_t?] = [900, 900]
    /// Pid version of the parent at the first and at the second token lookup.
    var parentVersions: [UInt32] = [77, 77]
    /// Pid version of the peer at the first and at the second token lookup.
    var peerVersions: [UInt32] = [55, 55]
    var parentCode: PeerCode?
    var parentExecutable: String?
    var peerExecutable: String?
    var arguments: [String]?
    /// What the app registered (`app_register_child`): app pid 900 version 77, child pid 4242
    /// version 55. `nil`: nothing registered.
    var registration: AppChildRegistry.Entry? = AppChildRegistry.Entry(
        app: ProcessIdentity(pid: 900, version: 77), child: ProcessIdentity(pid: 4242, version: 55))

    init() {
        let base = NSTemporaryDirectory() + "fondation-child-\(UUID().uuidString)"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: base + "/Fondation.app/Contents/Helpers", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/Fondation.app/Contents/MacOS", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/Other.app/Contents/Helpers", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/Application Support/Fondation", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/other", withIntermediateDirectories: true)
        for file in [
            "/Fondation.app/Contents/Helpers/fondationd", "/Fondation.app/Contents/MacOS/Fondation",
            "/Other.app/Contents/Helpers/fondationd", "/fondationd",
        ] {
            fm.createFile(atPath: base + file, contents: Data("x".utf8))
        }
        root = DaemonJobCheck.canonical(base) ?? base
        bundle = root + "/Fondation.app"
        daemon = bundle + "/Contents/Helpers/fondationd"
        dataDir = root + "/Application Support/Fondation"
        otherDir = root + "/other"
        parentCode = PeerCode(
            signatureValid: true, signingId: Self.appId, verifiedTeamId: Self.team, executablePath: bundle)
        parentExecutable = bundle + "/Contents/MacOS/Fondation"
        peerExecutable = daemon
        arguments = [daemon, "up", "--port", "50000", "--data-dir", dataDir]
    }

    /// The connection's audit token of the peer (pid version 55).
    var peer: ConnectionPeer { ConnectionPeer(pid: peerPid, auditToken: Self.token(pid: peerPid, version: 55)) }

    static func token(pid: pid_t, version: UInt32) -> [UInt32] {
        [501, 501, 20, 501, 20, UInt32(bitPattern: pid), 100_000, version]
    }

    func check(policy: AppParentPolicy = AppChildScenario.policy, dataDir: String? = nil) -> DaemonAppChildCheck {
        let registry = AppChildRegistry.inMemory()
        if let entry = registration { registry.register(app: entry.app, child: entry.child) }
        return DaemonAppChildCheck(
            dataDir: dataDir ?? self.dataDir, policy: policy, lookups: lookups(), registry: registry)
    }

    /// Fresh lookups (their call counters start at 0).
    func lookups() -> ProcessLookups {
        let s = self
        let parentCalls = Counter()
        let parentTokenCalls = Counter()
        let peerTokenCalls = Counter()
        let lookups = ProcessLookups(
            parentPid: { pid in
                guard pid == s.peerPid else { return nil }
                let n = parentCalls.next()
                return n < s.parentAnswers.count ? s.parentAnswers[n] : nil
            },
            auditToken: { pid in
                if pid == s.peerPid {
                    let n = peerTokenCalls.next()
                    return n < s.peerVersions.count ? Self.token(pid: pid, version: s.peerVersions[n]) : nil
                }
                if pid == s.parentPid {
                    let n = parentTokenCalls.next()
                    return n < s.parentVersions.count ? Self.token(pid: pid, version: s.parentVersions[n]) : nil
                }
                return nil
            },
            code: { token in
                token.count == 8 && token[5] == UInt32(bitPattern: s.parentPid) && token[7] == s.parentVersions[0]
                    ? s.parentCode : nil
            },
            executablePath: { pid in
                pid == s.peerPid ? s.peerExecutable : (pid == s.parentPid ? s.parentExecutable : nil)
            },
            arguments: { pid in pid == s.peerPid ? s.arguments : nil })
        return lookups
    }

    func accepts(signedExecutable: String? = nil, policy: AppParentPolicy = AppChildScenario.policy) -> Bool {
        check(policy: policy).accepts(peer: peer, signedExecutable: signedExecutable ?? daemon)
    }
}

extension AppChildRegistry {
    /// Every process is current, exits are never watched (tests drive them).
    static func inMemory(capacity: Int = AppChildRegistry.defaultCapacity) -> AppChildRegistry {
        AppChildRegistry(capacity: capacity, isCurrent: { _ in true }) { _, _ in {} }
    }
}

/// Counts calls across `@Sendable` closures.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value - 1
    }
}

struct DaemonAppChildTests {
    @Test func appChildIsAccepted() {
        let s = AppChildScenario()
        #expect(s.accepts())
        // `--data-dir=` form and a symlinked data directory resolve to the same place.
        var eq = s
        eq.arguments = [s.daemon, "up", "--data-dir=\(s.dataDir)"]
        #expect(eq.accepts())
        let link = s.root + "/link"
        #expect(symlink(s.dataDir, link) == 0)
        var viaLink = s
        viaLink.arguments = [s.daemon, "up", "--port", "50000", "--data-dir", link]
        #expect(viaLink.accepts())
        // A symlinked bundle path from the code signing services resolves to the same bundle.
        let appLink = s.root + "/AppLink.app"
        #expect(symlink(s.bundle, appLink) == 0)
        var viaAppLink = s
        viaAppLink.parentCode?.executablePath = appLink
        #expect(viaAppLink.accepts())
    }

    @Test func parentNotTheSignedAppIsRefused() {
        let s = AppChildScenario()
        // Not signed, signature broken, team not verified, another team, another identifier.
        var unsigned = s
        unsigned.parentCode = nil
        #expect(!unsigned.accepts())
        var invalid = s
        invalid.parentCode?.signatureValid = false
        #expect(!invalid.accepts())
        var unverified = s
        unverified.parentCode?.verifiedTeamId = nil
        #expect(!unverified.accepts())
        var otherTeam = s
        otherTeam.parentCode?.verifiedTeamId = "ZZZZZ99999"
        #expect(!otherTeam.accepts())
        var otherId = s
        otherId.parentCode?.signingId = "com.ultra.fondation.other"
        #expect(!otherId.accepts())
        var noId = s
        noId.parentCode?.signingId = nil
        #expect(!noId.accepts())
        // A policy with a malformed team or no identifier refuses everyone.
        #expect(!s.accepts(policy: AppParentPolicy(teamId: "bad", signingIds: [AppChildScenario.appId])))
        #expect(!s.accepts(policy: AppParentPolicy(teamId: AppChildScenario.team, signingIds: [])))
        // The signed code is not an app bundle, or its path is missing.
        var notApp = s
        notApp.parentCode?.executablePath = s.root + "/other"
        #expect(!notApp.accepts())
        var noPath = s
        noPath.parentCode?.executablePath = nil
        #expect(!noPath.accepts())
        // The parent's executable is not inside the signed bundle.
        var outside = s
        outside.parentExecutable = "/bin/bash"
        #expect(!outside.accepts())
        var none = s
        none.parentExecutable = nil
        #expect(!none.accepts())
        // No parent, or launchd (the app died and the daemon was reparented).
        var orphan = s
        orphan.parentAnswers = [1, 1]
        #expect(!orphan.accepts())
        var noParent = s
        noParent.parentAnswers = [nil, nil]
        #expect(!noParent.accepts())
    }

    @Test func executableOutsideTheParentBundleIsRefused() {
        let s = AppChildScenario()
        // fondationd of another app, a loose fondationd, a shell: kernel path.
        for exe in [s.root + "/Other.app/Contents/Helpers/fondationd", s.root + "/fondationd", "/bin/bash"] {
            var other = s
            other.peerExecutable = exe
            other.arguments = [exe, "up", "--data-dir", s.dataDir]
            #expect(!other.accepts(signedExecutable: exe), "\(exe)")
            #expect(!other.accepts(), "\(exe)")
        }
        var noExe = s
        noExe.peerExecutable = nil
        #expect(!noExe.accepts())
        // The signature names another file, or none.
        #expect(!s.accepts(signedExecutable: s.root + "/Other.app/Contents/Helpers/fondationd"))
        #expect(!s.check().accepts(peer: s.peer, signedExecutable: nil))
        // The first argument is not the program (an empty argv[0] would shift the vector).
        var shifted = s
        shifted.arguments = ["up", "--port", "50000", "--data-dir", s.dataDir]
        #expect(!shifted.accepts())
    }

    @Test func dataDirMustBeTheOneAppDirectory() {
        let s = AppChildScenario()
        let variants: [[String]?] = [
            nil,  // KERN_PROCARGS2 unreadable
            [],
            [s.daemon, "up", "--port", "7433"],  // Debug development daemon: no --data-dir
            [s.daemon, "up", "--data-dir", s.otherDir],
            [s.daemon, "up", "--data-dir", "Application Support/Fondation"],
            [s.daemon, "up", "--data-dir", s.root + "/nope"],
            [s.daemon, "up", "--data-dir", s.dataDir, "--data-dir", s.dataDir],
            [s.daemon, "up", "--data-dir", s.dataDir, "--data-dir=\(s.otherDir)"],
            [s.daemon, "up", "--data-dir"],
            [s.daemon, "up", "--data-dir="],
        ]
        for args in variants {
            var v = s
            v.arguments = args
            #expect(!v.accepts(), "\(String(describing: args))")
        }
        // The check itself must know the app directory.
        #expect(!s.check(dataDir: "").accepts(peer: s.peer, signedExecutable: s.daemon))
        #expect(!s.check(dataDir: s.otherDir).accepts(peer: s.peer, signedExecutable: s.daemon))
    }

    @Test func changesWhileCheckingAreRefused() {
        let s = AppChildScenario()
        // The peer's parent pid changed after the parent was checked.
        var reparented = s
        reparented.parentAnswers = [900, 1]
        #expect(!reparented.accepts())
        var moved = s
        moved.parentAnswers = [900, 901]
        #expect(!moved.accepts())
        // The parent died and its pid was reused (another pid version), or it is gone.
        var reused = s
        reused.parentVersions = [77, 78]
        #expect(!reused.accepts())
        var gone = s
        gone.parentVersions = [77]
        #expect(!gone.accepts())
        // The peer exec'd or its pid was reused since it connected, before or after the check.
        var execBefore = s
        execBefore.peerVersions = [56, 56]
        #expect(!execBefore.accepts())
        var execAfter = s
        execAfter.peerVersions = [55, 56]
        #expect(!execAfter.accepts())
        var peerGone = s
        peerGone.peerVersions = [55]
        #expect(!peerGone.accepts())
        // A connection token that does not name the peer pid.
        let bad = ConnectionPeer(pid: s.peerPid, auditToken: AppChildScenario.token(pid: 1, version: 55))
        #expect(!s.check().accepts(peer: bad, signedExecutable: s.daemon))
        let short = ConnectionPeer(pid: s.peerPid, auditToken: [1, 2, 3])
        #expect(!s.check().accepts(peer: short, signedExecutable: s.daemon))
        #expect(!DaemonAppChildCheck.refuseAll.accepts(peer: s.peer, signedExecutable: s.daemon))
    }

    /// `DaemonPeerCheck.isAppDaemon`: the daemon signature check stays for the app child; the
    /// launchd branch is still tried when the app child check refuses; both refuse by default.
    @Test func peerCheckAcceptsEitherBranch() {
        let s = AppChildScenario()
        let app = FakeDaemonApp()
        let policy = DaemonPeerPolicy.signed(teamId: AppChildScenario.team, signingId: "fondationd")
        func code(_ exe: String, valid: Bool = true) -> PeerCode {
            PeerCode(signatureValid: valid, signingId: "fondationd", verifiedTeamId: AppChildScenario.team, executablePath: exe)
        }
        func check(_ code: PeerCode?, job: DaemonJobCheck = .refuseAll, child: DaemonAppChildCheck = .refuseAll,
                   policy: DaemonPeerPolicy = policy) -> DaemonPeerCheck {
            DaemonPeerCheck(policy: policy, lockHolder: { 4242 }, daemonJob: job, appChild: child) { _, _ in code }
        }
        // App child, no launchd job.
        #expect(check(code(s.daemon), child: s.check()).isAppDaemon(s.peer))
        // The daemon signature is still required.
        #expect(!check(code(s.daemon, valid: false), child: s.check()).isAppDaemon(s.peer))
        #expect(!check(nil, child: s.check()).isAppDaemon(s.peer))
        #expect(!check(code(s.daemon), child: s.check(), policy: .refuseAll).isAppDaemon(s.peer))
        #expect(!check(code(s.daemon), child: s.check()).isAppDaemon(nil))
        // Launchd branch unchanged: accepted with the job, child check refusing.
        let job = app.job()
        #expect(check(code(app.daemon), job: app.check { job }).isAppDaemon(s.peer))
        #expect(check(code(app.daemon), job: app.check { job }, child: s.check()).isAppDaemon(s.peer))
        // Neither.
        #expect(!check(code(app.daemon)).isAppDaemon(s.peer))
        let childCode = code(s.daemon)
        #expect(!DaemonPeerCheck(policy: policy, lockHolder: { 4242 }) { _, _ in childCode }.isAppDaemon(s.peer))
    }

    @Test func appParentPolicyOfTheFondationApp() {
        #expect(AppParentPolicy.fondationApp.teamId == "M968YV4J8W")
        #expect(AppParentPolicy.fondationApp.signingIds == ["com.ultra.fondation.mac"])
    }

    @Test func procargs2Parsing() {
        func buffer(argc: Int32, _ parts: [String], padding: Int = 3, env: [String] = []) -> [UInt8] {
            var out = withUnsafeBytes(of: argc) { Array($0) }
            out += Array("/exec/path".utf8) + [UInt8](repeating: 0, count: padding)
            for p in parts + env { out += Array(p.utf8) + [0] }
            return out
        }
        let args = ["/a/fondationd", "up", "--data-dir", "/x y/Fondation"]
        #expect(ProcessArguments.parse(procargs2: buffer(argc: 4, args, env: ["SECRET=1"])) == args)
        // Only argc strings: the environment is never read.
        #expect(ProcessArguments.parse(procargs2: buffer(argc: 2, args, env: ["SECRET=1"])) == ["/a/fondationd", "up"])
        // Truncated, claims more than it has, bad argc, not UTF-8.
        #expect(ProcessArguments.parse(procargs2: [1, 0]) == nil)
        #expect(ProcessArguments.parse(procargs2: buffer(argc: 9, args)) == nil)
        #expect(ProcessArguments.parse(procargs2: buffer(argc: 0, args)) == nil)
        #expect(ProcessArguments.parse(procargs2: buffer(argc: -1, args)) == nil)
        var bad = buffer(argc: 1, ["x"])
        bad.insert(0xFF, at: bad.count - 1)
        #expect(ProcessArguments.parse(procargs2: bad) == nil)
        let noNul = withUnsafeBytes(of: Int32(1)) { Array($0) } + Array("/exec".utf8)
        #expect(ProcessArguments.parse(procargs2: noNul) == nil)
    }

    /// Read only, on this test process: the real lookups answer for a live process and refuse
    /// a pid that does not exist.
    @Test func realLookupsOnThisProcess() throws {
        let me = getpid()
        #expect(ProcessInfoReader.parentPid(of: me) == getppid())
        let token = try #require(ProcessInfoReader.auditToken(of: me))
        #expect(token[5] == UInt32(bitPattern: me))
        #expect(DaemonAppChildCheck.same(ProcessInfoReader.auditToken(of: me), token))
        let args = try #require(ProcessArguments.of(pid: me))
        #expect(args.count == CommandLine.arguments.count)
        #expect(args.first == CommandLine.arguments.first)
        #expect(ProcessInfoReader.parentPid(of: 999_999) == nil)
        #expect(ProcessInfoReader.auditToken(of: 999_999) == nil)
        #expect(ProcessArguments.of(pid: 999_999) == nil)
        #expect(ProcessInfoReader.parentPid(of: 0) == nil)
        // This test runner is not a child of the Fondation app.
        let check = DaemonAppChildCheck.system(dataDir: NSTemporaryDirectory(), registry: .system())
        let peer = ConnectionPeer(pid: me, auditToken: token)
        #expect(!check.accepts(peer: peer, signedExecutable: ProcessPath.of(pid: me)))
    }
}
