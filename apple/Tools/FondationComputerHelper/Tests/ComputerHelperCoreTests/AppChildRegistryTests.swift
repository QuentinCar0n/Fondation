import Darwin
import Foundation
import Testing

@testable import ComputerHelperCore

/// The signed app (pid 900, pid version 77) registering its child 4242 (pid version 55), on the
/// files of an `AppChildScenario`. Each field can be changed to build a refusal.
struct RegistrarScenario: Sendable {
    let s = AppChildScenario()
    var appCode: PeerCode?
    /// Kernel executable of the app pid (`proc_pidpath`).
    var appExecutable: String?
    /// Pid versions of the app at each token lookup (the last one repeats).
    var appVersions: [UInt32] = [77]
    /// Parent of the child at each lookup (the last one repeats).
    var childParents: [pid_t?] = [900]
    /// Pid versions of the child at each token lookup (the last one repeats).
    var childVersions: [UInt32] = [55]
    var childExecutable: String?

    init() {
        appCode = PeerCode(
            signatureValid: true, signingId: AppChildScenario.appId, verifiedTeamId: AppChildScenario.team,
            executablePath: s.bundle, mainExecutablePath: s.bundle + "/Contents/MacOS/Fondation")
        appExecutable = s.bundle + "/Contents/MacOS/Fondation"
        childExecutable = s.daemon
    }

    /// The connection's audit token of the app (pid version 77).
    var appPeer: ConnectionPeer { ConnectionPeer(pid: 900, auditToken: AppChildScenario.token(pid: 900, version: 77)) }

    func registrar(_ registry: AppChildRegistry, policy: AppParentPolicy = AppChildScenario.policy) -> AppChildRegistrar {
        let r = self
        let appCalls = Counter()
        let childCalls = Counter()
        let parentCalls = Counter()
        @Sendable func pick<T>(_ list: [T], _ n: Int) -> T? { list.isEmpty ? nil : list[min(n, list.count - 1)] }
        let lookups = ProcessLookups(
            parentPid: { pid in pid == 4242 ? pick(r.childParents, parentCalls.next()) ?? nil : nil },
            auditToken: { pid in
                if pid == 900 { return pick(r.appVersions, appCalls.next()).map { AppChildScenario.token(pid: 900, version: $0) } }
                if pid == 4242 { return pick(r.childVersions, childCalls.next()).map { AppChildScenario.token(pid: 4242, version: $0) } }
                return nil
            },
            code: { token in token.count == 8 && token[5] == 900 && token[7] == 77 ? r.appCode : nil },
            executablePath: { pid in pid == 900 ? r.appExecutable : (pid == 4242 ? r.childExecutable : nil) },
            arguments: { _ in nil })
        return AppChildRegistrar(policy: policy, lookups: lookups, registry: registry)
    }

    func register(_ registry: AppChildRegistry = .inMemory(), peer: ConnectionPeer? = nil, child: pid_t = 4242)
        -> AppChildRegistrar.Outcome
    {
        registrar(registry).register(peer: peer ?? appPeer, childPid: child)
    }
}

/// Exit watches the test fires by hand.
final class ManualExits: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [(pid_t, @Sendable () -> Void)] = []
    private(set) var cancelled = 0

    var watch: AppChildRegistry.ExitWatch {
        { [self] pid, onExit in
            lock.lock()
            handlers.append((pid, onExit))
            lock.unlock()
            return { [self] in
                lock.lock()
                cancelled += 1
                lock.unlock()
            }
        }
    }

    func exit(_ pid: pid_t) {
        lock.lock()
        let fire = handlers.filter { $0.0 == pid }.map(\.1)
        lock.unlock()
        for f in fire { f() }
    }
}

struct AppChildRegistryTests {
    static let app = ProcessIdentity(pid: 900, version: 77)
    static let child = ProcessIdentity(pid: 4242, version: 55)

    // MARK: Registration accepted only from the signed app

    @Test func signedAppRegistersItsChild() {
        let r = RegistrarScenario()
        let registry = AppChildRegistry.inMemory()
        #expect(r.register(registry) == .registered)
        #expect(registry.entries == [AppChildRegistry.Entry(app: Self.app, child: Self.child)])
        #expect(registry.parent(of: Self.child) == Self.app)
    }

    @Test func onlyTheSignedAppMayRegister() {
        let base = RegistrarScenario()
        var variants: [RegistrarScenario] = []
        var unsigned = base
        unsigned.appCode = nil
        variants.append(unsigned)
        var invalid = base
        invalid.appCode?.signatureValid = false
        variants.append(invalid)
        var unverified = base
        unverified.appCode?.verifiedTeamId = nil
        variants.append(unverified)
        var otherTeam = base
        otherTeam.appCode?.verifiedTeamId = "ZZZZZ99999"
        variants.append(otherTeam)
        var otherId = base
        otherId.appCode?.signingId = "com.example.other"
        variants.append(otherId)
        var notApp = base
        notApp.appCode?.executablePath = base.s.root + "/other"
        variants.append(notApp)
        var noMain = base
        noMain.appCode?.mainExecutablePath = nil
        variants.append(noMain)
        var mainOutside = base
        mainOutside.appCode?.mainExecutablePath = "/bin/zsh"
        variants.append(mainOutside)
        // The peer's kernel executable is not the bundle's main executable.
        var otherExe = base
        otherExe.appExecutable = "/bin/zsh"
        variants.append(otherExe)
        var noExe = base
        noExe.appExecutable = nil
        variants.append(noExe)
        // The peer exec'd since it connected (pid version changed), or is gone.
        var execd = base
        execd.appVersions = [78]
        variants.append(execd)
        var gone = base
        gone.appVersions = []
        variants.append(gone)
        for (i, v) in variants.enumerated() {
            let registry = AppChildRegistry.inMemory()
            #expect(v.register(registry) == .notApp, "variant \(i)")
            #expect(registry.entries.isEmpty, "variant \(i)")
        }
        // Another team or identifier in the policy, no peer (stdio), a bad token.
        let registry = AppChildRegistry.inMemory()
        let otherPolicy = AppParentPolicy(teamId: "ZZZZZ99999", signingIds: [AppChildScenario.appId])
        #expect(base.registrar(registry, policy: otherPolicy).register(peer: base.appPeer, childPid: 4242) == .notApp)
        #expect(base.registrar(registry).register(peer: nil, childPid: 4242) == .notApp)
        let badToken = ConnectionPeer(pid: 900, auditToken: [1, 2, 3])
        #expect(base.register(registry, peer: badToken) == .notApp)
        let otherPid = ConnectionPeer(pid: 900, auditToken: AppChildScenario.token(pid: 901, version: 77))
        #expect(base.register(registry, peer: otherPid) == .notApp)
        #expect(AppChildRegistrar.refuseAll.register(peer: base.appPeer, childPid: 4242) == .notApp)
        #expect(registry.entries.isEmpty)
    }

    @Test func onlyTheAppsOwnFondationdChildIsRegistered() {
        let base = RegistrarScenario()
        var variants: [RegistrarScenario] = []
        // Not a child of the app (now, or by the second look).
        var stranger = base
        stranger.childParents = [1]
        variants.append(stranger)
        var moved = base
        moved.childParents = [900, 1]
        variants.append(moved)
        var noParent = base
        noParent.childParents = [nil]
        variants.append(noParent)
        // A child of the app that is not its fondationd (a shell, another app's daemon).
        var shell = base
        shell.childExecutable = "/bin/zsh"
        variants.append(shell)
        var otherDaemon = base
        otherDaemon.childExecutable = base.s.root + "/Other.app/Contents/Helpers/fondationd"
        variants.append(otherDaemon)
        // The child exec'd or died while checked, or cannot be read.
        var execd = base
        execd.childVersions = [55, 56]
        variants.append(execd)
        var gone = base
        gone.childVersions = []
        variants.append(gone)
        // The app exec'd while the child was checked.
        var appExecd = base
        appExecd.appVersions = [77, 78]
        variants.append(appExecd)
        for (i, v) in variants.enumerated() {
            let registry = AppChildRegistry.inMemory()
            #expect(v.register(registry) == .notChild, "variant \(i)")
            #expect(registry.entries.isEmpty, "variant \(i)")
        }
        let registry = AppChildRegistry.inMemory()
        for pid: pid_t in [0, 1, 900, 5555] {
            #expect(base.register(registry, child: pid) == .notChild, "\(pid)")
        }
        #expect(registry.entries.isEmpty)
    }

    // MARK: Child accepted only when registered by its parent

    @Test func childAcceptedOnlyWhenRegisteredByThatParent() {
        let s = AppChildScenario()
        #expect(s.accepts())
        // Nothing registered: the zshenv case (a shell the app started execs fondationd; right
        // parent, right binary, right arguments, never registered).
        var unregistered = s
        unregistered.registration = nil
        #expect(!unregistered.accepts())
        // Registered by another process: another pid, or the same pid with another pid version
        // (the app that registered exited and its pid was reused, or the parent exec'd the app
        // binary after forking the daemon).
        for app in [ProcessIdentity(pid: 901, version: 77), ProcessIdentity(pid: 900, version: 76)] {
            var other = s
            other.registration = AppChildRegistry.Entry(app: app, child: Self.child)
            #expect(!other.accepts(), "\(app)")
        }
        // Another child registered (the app registered its real daemon, not this process).
        var sibling = s
        sibling.registration = AppChildRegistry.Entry(app: Self.app, child: ProcessIdentity(pid: 4343, version: 55))
        #expect(!sibling.accepts())
    }

    @Test func stalePidVersionIsRefused() {
        let s = AppChildScenario()
        // Registered at version 54: the pid now runs another image (exec) or another process.
        var stale = s
        stale.registration = AppChildRegistry.Entry(app: Self.app, child: ProcessIdentity(pid: 4242, version: 54))
        #expect(!stale.accepts())
        // Registered right, but the peer exec'd since (version 56 now and at connect).
        var execd = s
        execd.peerVersions = [56, 56]
        #expect(!execd.accepts())
        // The parent exec'd after registering (version 78 now).
        var parentExecd = s
        parentExecd.parentVersions = [78, 78]
        #expect(!parentExecd.accepts())
    }

    /// Registrar and check sharing one registry, as in the helper: the app registers its real
    /// daemon; a second fondationd child of the same app (the zshenv exec) is refused.
    @Test func registrarAndCheckShareTheRegistry() {
        let r = RegistrarScenario()
        let registry = AppChildRegistry.inMemory()
        #expect(r.register(registry) == .registered)
        let s = r.s
        // The check on the shared registry, with the scenario's lookups.
        let check = DaemonAppChildCheck(
            dataDir: s.dataDir, policy: AppChildScenario.policy, lookups: s.lookups(), registry: registry)
        #expect(check.accepts(peer: s.peer, signedExecutable: s.daemon))
        // Pid 4343, same parent, same binary and arguments, never registered.
        var zshenv = s
        zshenv.peerPid = 4343
        let zshCheck = DaemonAppChildCheck(
            dataDir: s.dataDir, policy: AppChildScenario.policy, lookups: zshenv.lookups(), registry: registry)
        #expect(!zshCheck.accepts(peer: zshenv.peer, signedExecutable: s.daemon))
    }

    // MARK: Lifetime

    @Test func registrationDroppedOnChildOrAppExit() {
        for exiting in [Self.child.pid, Self.app.pid] {
            let exits = ManualExits()
            let registry = AppChildRegistry(isCurrent: { _ in true }, watch: exits.watch)
            registry.register(app: Self.app, child: Self.child)
            #expect(registry.parent(of: Self.child) == Self.app)
            exits.exit(exiting)
            #expect(registry.entries.isEmpty, "exit of \(exiting)")
            #expect(registry.parent(of: Self.child) == nil)
            #expect(exits.cancelled == 2)
        }
    }

    @Test func reRegistrationReplacesAndCapacityIsBounded() {
        let exits = ManualExits()
        let registry = AppChildRegistry(capacity: 2, isCurrent: { _ in true }, watch: exits.watch)
        registry.register(app: Self.app, child: Self.child)
        // The same app registers its next daemon: the first one is dropped.
        let next = ProcessIdentity(pid: 4300, version: 60)
        registry.register(app: Self.app, child: next)
        #expect(registry.entries == [AppChildRegistry.Entry(app: Self.app, child: next)])
        #expect(registry.parent(of: Self.child) == nil)
        // The old entry's exit watch no longer drops the new one.
        exits.exit(Self.child.pid)
        #expect(registry.parent(of: next) == Self.app)
        // Another registration naming the same child pid replaces the entry too.
        let otherApp = ProcessIdentity(pid: 901, version: 1)
        registry.register(app: otherApp, child: ProcessIdentity(pid: 4300, version: 61))
        #expect(registry.entries.count == 1)
        #expect(registry.parent(of: next) == nil)
        // Beyond the capacity, the oldest goes.
        registry.register(app: ProcessIdentity(pid: 902, version: 1), child: ProcessIdentity(pid: 5000, version: 1))
        registry.register(app: ProcessIdentity(pid: 903, version: 1), child: ProcessIdentity(pid: 5001, version: 1))
        #expect(registry.entries.map(\.app.pid) == [902, 903])
        // Capacity 0 and `none` keep nothing.
        AppChildRegistry.none.register(app: Self.app, child: Self.child)
        #expect(AppChildRegistry.none.entries.isEmpty)
        #expect(AppChildRegistry.none.parent(of: Self.child) == nil)
    }

    @Test func staleEntriesAreDroppedAtTheNextRegistration() {
        let alive = Counter()
        let dead = ProcessIdentity(pid: 4242, version: 55)
        let registry = AppChildRegistry(
            isCurrent: { id in _ = alive.next(); return id != dead }, watch: { _, _ in {} })
        registry.register(app: Self.app, child: dead)
        registry.register(app: ProcessIdentity(pid: 901, version: 1), child: ProcessIdentity(pid: 4300, version: 1))
        #expect(registry.entries.map(\.app.pid) == [901])
    }

    /// The real exit watch, on a real child process of this test.
    @Test func realExitWatchDropsTheEntry() async throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["30"]
        try proc.run()
        let pid = proc.processIdentifier
        let token = try #require(ProcessInfoReader.auditToken(of: pid))
        let child = try #require(ProcessIdentity(token: token))
        let me = try #require(ProcessInfoReader.auditToken(of: getpid()).flatMap(ProcessIdentity.init(token:)))
        let registry = AppChildRegistry.system()
        registry.register(app: me, child: child)
        #expect(registry.parent(of: child) == me)
        proc.terminate()
        proc.waitUntilExit()
        for _ in 0..<100 where !registry.entries.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(registry.entries.isEmpty)
    }

    // MARK: Router

    @Test func routerRegistersWithoutTheTokenOnlyForTheApp() async throws {
        let r = RegistrarScenario()
        let registry = AppChildRegistry.inMemory()
        let router = RequestRouter(
            backend: FakeBackend(), state: HelperState(), auth: .token({ testToken }),
            registrar: r.registrar(registry))
        let line = requestLine(AppChildRegistrar.tool, #"{"pid":4242}"#, token: nil)
        // No peer (stdio) or another process: app_only.
        let none = try decodeResponse(await router.handle(line: line, peer: nil))
        #expect(none.error == HelperErrorBody(code: .permissionMissing, message: "app_only"))
        let stranger = ConnectionPeer(pid: 777, auditToken: AppChildScenario.token(pid: 777, version: 1))
        let refused = try decodeResponse(await router.handle(line: line, peer: stranger))
        #expect(refused.error?.message == "app_only")
        #expect(registry.entries.isEmpty)
        // Not its child: app_child.
        let notChild = try decodeResponse(
            await router.handle(line: requestLine(AppChildRegistrar.tool, #"{"pid":5555}"#, token: nil), peer: r.appPeer))
        #expect(notChild.error?.message == "app_child")
        // Bad pid argument.
        for args in [#"{}"#, #"{"pid":"4242"}"#, #"{"pid":1}"#, #"{"pid":-3}"#, #"{"pid":4294967296}"#] {
            let bad = try decodeResponse(
                await router.handle(line: requestLine(AppChildRegistrar.tool, args, token: nil), peer: r.appPeer))
            #expect(bad.error?.code == "invalid_args", "\(args)")
        }
        // The signed app, no token needed.
        let ok = try decodeResponse(await router.handle(line: line, peer: r.appPeer))
        #expect(ok.ok)
        #expect(ok.result?["registered"] == .bool(true))
        #expect(registry.parent(of: Self.child) == Self.app)
        // Every other request still needs the token, from the app too.
        let status = try decodeResponse(await router.handle(line: requestLine("status", token: nil), peer: r.appPeer))
        #expect(status.error?.code == "unauthorized")
        // The default router registers nothing.
        let (plain, _, _) = makeRouter()
        let def = try decodeResponse(await plain.handle(line: line, peer: r.appPeer))
        #expect(def.error?.message == "app_only")
    }
}
