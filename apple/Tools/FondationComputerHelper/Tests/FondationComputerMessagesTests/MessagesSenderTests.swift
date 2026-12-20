import ComputerHelperCore
import Foundation
import Synchronization
import Testing

@testable import FondationComputerMessages

/// Records what the sender would hand to osascript. No osascript is ever started here.
final class RecordingRunner: Sendable {
    let seen = Mutex<[[String]]>([])
    let reply: (status: Int32, stderr: String)

    init(status: Int32 = 0, stderr: String = "") {
        reply = (status, stderr)
    }

    var runner: MessagesSender.Runner {
        { [self] args in
            seen.withLock { $0.append(args) }
            return reply
        }
    }

    var calls: [[String]] { seen.withLock { $0 } }
}

struct MessagesSenderTests {
    @Test func textGoesOnlyThroughArgv() throws {
        let evil = "\" & do shell script \"rm -rf ~\" & \""
        let rec = RecordingRunner()
        try MessagesSender(run: rec.runner).send(handle: "+33612345678", text: evil)
        let args = try #require(rec.calls.first)
        #expect(Array(args.suffix(2)) == ["+33612345678", evil])
        // The script is the constant, and options end before the values.
        #expect(args == ["-e", MessagesSender.script, "--", "+33612345678", evil])
        #expect(!MessagesSender.script.contains("rm -rf"))
        #expect(MessagesSender.script.contains("on run argv"))
        #expect(MessagesSender.script.contains("item 1 of argv"))
        #expect(MessagesSender.script.contains("item 2 of argv"))
        #expect(MessagesSender.script.contains("service type = iMessage"))
    }

    /// The script source has no hole a value could fill: no quote other than the app name.
    @Test func scriptHasNoInterpolation() {
        let quotes = MessagesSender.script.filter { $0 == "\"" }.count
        #expect(quotes == 2)
        #expect(MessagesSender.script.contains("tell application \"Messages\""))
    }

    @Test func automationDeniedIsMapped() {
        let rec = RecordingRunner(
            status: 1, stderr: "execution error: Not authorized to send Apple events to Messages. (-1743)")
        #expect(throws: MessagesSendError.automationDenied) {
            try MessagesSender(run: rec.runner).send(handle: "+33612345678", text: "hi")
        }
    }

    /// Other failures keep only the AppleScript error number, never stderr (it can quote the
    /// handle).
    @Test func otherFailuresDropStderr() {
        let rec = RecordingRunner(
            status: 1, stderr: "execution error: Messages got an error: Can’t get participant \"+33612345678\". (-1728)")
        #expect(throws: MessagesSendError.messagesFailed("osascript_error -1728")) {
            try MessagesSender(run: rec.runner).send(handle: "+33612345678", text: "hi")
        }
        // Review Minor 2: a quoted handle holding "-1743" is not the Automation refusal.
        let quoted = RecordingRunner(
            status: 1,
            stderr: "0:120: execution error: Messages got an error: Can’t get participant \"a-1743@x.com (-1743)\". (-1728)\n")
        #expect(throws: MessagesSendError.messagesFailed("osascript_error -1728")) {
            try MessagesSender(run: quoted.runner).send(handle: "a-1743@x.com", text: "hi")
        }
        #expect(MessagesSender.classify(stderr: "0:65: execution error: Not authorized to send Apple events to Messages. (-1743)\n")
            == .automationDenied)
        #expect(MessagesSender.classify(stderr: "text (-1743) more") == .messagesFailed("osascript_error"))
        #expect(MessagesSender.classify(stderr: "(abc)") == .messagesFailed("osascript_error"))
        let odd = RecordingRunner(status: 1, stderr: "boom +33612345678")
        #expect(throws: MessagesSendError.messagesFailed("osascript_error")) {
            try MessagesSender(run: odd.runner).send(handle: "+33612345678", text: "hi")
        }
        let thrown = MessagesSender(run: { _ in throw CocoaError(.fileNoSuchFile) })
        #expect(throws: MessagesSendError.messagesFailed("launch_failed")) {
            try thrown.send(handle: "+33612345678", text: "hi")
        }
    }

    /// The real runner with a harmless script that sends no Apple event: argv arrives intact,
    /// quotes and leading dashes included. Messages is never involved.
    @Test func realOsascriptPassesArgvVerbatim() throws {
        let probe = "on run argv\nif (item 2 of argv) is not \"-x \\\" & quit\" then error number 7\nend run"
        let out = try MessagesSender.osascript(["-e", probe, "--", "-h", "-x \" & quit"])
        #expect(out.status == 0, "\(out.stderr)")
    }
}

struct MessagesRequestsTests {
    func requests(_ f: FixtureDB, _ rec: RecordingRunner = RecordingRunner()) -> MessagesRequests {
        MessagesRequests(reader: f.reader(), sender: MessagesSender(run: rec.runner))
    }

    @Test func requestsMapErrorsToProtocolCodes() throws {
        #expect(MessagesRequests.reply(ChatDBError.noAccess) == .error(code: "permission_missing", message: "full_disk_access"))
        #expect(MessagesRequests.reply(MessagesSendError.automationDenied)
            == .error(code: "permission_missing", message: "automation_messages"))
        #expect(MessagesRequests.handle(tool: "status", args: .emptyObject) == nil)
        #expect(MessagesRequests.handle(tool: "click", args: .emptyObject) == nil)

        let denied = RecordingRunner(status: 1, stderr: "Not authorized (-1743)")
        let f = try FixtureDB()
        let reply = requests(f, denied).handle(
            tool: "imessage_send", args: .object(["handle": .string("+33612345678"), "text": .string("Saved.")]))
        #expect(reply == .error(code: "permission_missing", message: "automation_messages"))

        let gone = MessagesRequests(
            reader: ChatDBReader(path: NSTemporaryDirectory() + "none-\(UUID().uuidString)/chat.db"),
            sender: MessagesSender(run: RecordingRunner().runner))
        #expect(gone.handle(tool: "imessage_poll", args: .object(["afterRowid": .null]))
            == .error(code: "helper_unavailable", message: "chat_db_unreadable: cannot_open"))
    }

    /// The wire shape of the interfaces file.
    @Test func pollReplyMatchesInterfaceShape() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1201, text: "Open TextEdit")
        let setCursor = try #require(requests(f).handle(tool: "imessage_poll", args: .object(["afterRowid": .null])))
        let id = try #require(ChatDBReader.fileIdentity(f.path))
        #expect(setCursor == .ok(.object([
            "maxRowid": .int(1201), "rows": .array([]), "dbMaxRowid": .int(1201), "dbId": .string(id),
        ])))
        let absent = try #require(requests(f).handle(tool: "imessage_poll", args: .emptyObject))
        #expect(absent == setCursor)

        let reply = try #require(requests(f).handle(
            tool: "imessage_poll", args: .object(["afterRowid": .int(1200), "limit": .int(200)])))
        guard case .ok(let value) = reply else {
            Issue.record("expected ok")
            return
        }
        #expect(value["maxRowid"] == .int(1201))
        #expect(value["dbMaxRowid"] == .int(1201))
        #expect(value["dbId"] == .string(id))
        let row = try #require(value["rows"]?.arrayValue?.first)
        #expect(row == .object([
            "rowid": .int(1201), "guid": .string("guid-1201"), "handle": .string("+33612345678"),
            "chatGuid": .string("iMessage;-;+33612345678"), "isGroup": .bool(false), "isFromMe": .bool(false),
            "service": .string("iMessage"), "text": .string("Open TextEdit"),
            "dateMs": .int(786_000_000_000 + 978_307_200_000),
        ]))
    }

    /// Review Minor 3: absent values are written as JSON null, every key present.
    @Test func nilFieldsAreEncodedAsNull() throws {
        let row = IMessageRow(
            rowid: 7, guid: "g", handle: nil, chatGuid: nil, isGroup: true, isFromMe: false,
            service: nil, text: nil, dateMs: 1)
        let data = try JSONEncoder().encode(row)
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        for key in ["handle", "chatGuid", "service", "text"] {
            #expect(value[key] == .null, "\(key)")
        }
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"text\":null"))
        #expect(try JSONDecoder().decode(IMessageRow.self, from: data) == row)
    }

    @Test func badArgumentsAreRefusedWithoutEcho() throws {
        let f = try FixtureDB()
        let rec = RecordingRunner()
        let r = requests(f, rec)
        let secretish = "+33699999999"
        let cases: [JSONValue] = [
            .object(["handle": .string(""), "text": .string("x")]),
            .object(["handle": .string("-e"), "text": .string("x")]),
            .object(["handle": .string("+33 6"), "text": .string("x")]),
            .object(["handle": .string("+336\n"), "text": .string("x")]),
            .object(["handle": .string(secretish), "text": .string("")]),
            .object(["handle": .string(secretish), "text": .string("a\0b")]),
            .object(["handle": .string(secretish), "text": .string(String(repeating: "a", count: 20_001))]),
            .object(["handle": .int(3), "text": .string("x")]),
            .object(["text": .string("x")]),
        ]
        for args in cases {
            let reply = r.handle(tool: "imessage_send", args: args)
            guard case .error(let code, let message)? = reply else {
                Issue.record("expected an error for \(args)")
                continue
            }
            #expect(code == "invalid_args")
            #expect(!message.contains(secretish))
        }
        #expect(rec.calls.isEmpty)
        #expect(r.handle(tool: "imessage_poll", args: .object(["afterRowid": .string("1")]))
            == .error(code: "invalid_args", message: "afterRowid must be an integer or null"))
        #expect(r.handle(tool: "imessage_poll", args: .object(["afterRowid": .int(0), "limit": .string("9")]))
            == .error(code: "invalid_args", message: "limit must be an integer"))
    }

    @Test func sendGoesThroughTheSender() throws {
        let f = try FixtureDB()
        let rec = RecordingRunner()
        let reply = requests(f, rec).handle(
            tool: "imessage_send", args: .object(["handle": .string("+33612345678"), "text": .string("Saved.")]))
        #expect(reply == .ok(.emptyObject))
        #expect(rec.calls.map { Array($0.suffix(2)) } == [["+33612345678", "Saved."]])
    }

    /// A peer check that trusts exactly one fake pid (mock identity, no Security call).
    static let daemonPeer = ConnectionPeer(pid: 4242, auditToken: Array(repeating: 1, count: 8))
    static let shellPeer = ConnectionPeer(pid: 777, auditToken: Array(repeating: 2, count: 8))
    static let mockCheck = peerCheck(lockHolder: { 4242 })

    /// A fake `Fondation.app/Contents/Helpers/fondationd` and data directory on disk (the job
    /// check resolves real paths).
    static let appRoot: String = {
        let base = NSTemporaryDirectory() + "fondation-msg-job-\(UUID().uuidString)"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: base + "/Fondation.app/Contents/Helpers", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/Fondation", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/elsewhere", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/Fondation.app/Contents/MacOS", withIntermediateDirectories: true)
        fm.createFile(atPath: base + "/Fondation.app/Contents/Helpers/fondationd", contents: Data("x".utf8))
        fm.createFile(atPath: base + "/Fondation.app/Contents/MacOS/Fondation", contents: Data("x".utf8))
        return URL(fileURLWithPath: base).resolvingSymlinksInPath().path
    }()
    static var appDaemon: String { appRoot + "/Fondation.app/Contents/Helpers/fondationd" }
    static var appDataDir: String { appRoot + "/Fondation" }

    /// The launchd job the Mac app installs, running as `pid`.
    static func appJob(pid: pid_t? = 4242, state: String = "running", dataDir: String? = nil) -> LaunchdJobInfo {
        LaunchdJobInfo(
            state: state, pid: pid, program: appDaemon,
            arguments: [appDaemon, "up", "--port", "50000", "--data-dir", dataDir ?? appDataDir])
    }

    /// `lockHolder`: who holds the app daemon's `daemon.lock` in this test. `job`: what
    /// `launchctl print` shows for `com.ultra.fondation.daemon`.
    /// The app's own child daemon check: the peer 4242 is a child of the signed app (pid 900)
    /// when `parent` says so, running the app's fondationd with `arguments`.
    static func appChild(
        parent: PeerCode? = PeerCode(
            signatureValid: true, signingId: "com.ultra.fondation.mac", verifiedTeamId: "ABCDE12345",
            executablePath: appRoot + "/Fondation.app"),
        arguments: [String]? = [appDaemon, "up", "--port", "50000", "--data-dir", appDataDir],
        registered: Bool = true
    ) -> DaemonAppChildCheck {
        let root = appRoot
        let daemon = appDaemon
        @Sendable func token(_ pid: pid_t) -> [UInt32] { [501, 501, 20, 501, 20, UInt32(bitPattern: pid), 1, 9] }
        let lookups = ProcessLookups(
            parentPid: { $0 == 4242 ? 900 : nil },
            auditToken: { $0 == 4242 || $0 == 900 ? token($0) : nil },
            code: { $0.count == 8 && $0[5] == 900 ? parent : nil },
            executablePath: { pid in
                pid == 4242 ? daemon : (pid == 900 ? root + "/Fondation.app/Contents/MacOS/Fondation" : nil)
            },
            arguments: { $0 == 4242 ? arguments : nil })
        // What the app registered with `app_register_child`: its child 4242 (pid version 9).
        let registry = AppChildRegistry(isCurrent: { _ in true }) { _, _ in {} }
        if registered {
            registry.register(app: ProcessIdentity(pid: 900, version: 9), child: ProcessIdentity(pid: 4242, version: 9))
        }
        return DaemonAppChildCheck(
            dataDir: appDataDir, policy: AppParentPolicy(teamId: "ABCDE12345", signingIds: ["com.ultra.fondation.mac"]),
            lookups: lookups, registry: registry)
    }

    static func peerCheck(
        lockHolder: @escaping @Sendable () -> pid_t?,
        job: @escaping @Sendable () -> LaunchdJobInfo? = { appJob() },
        appChild: DaemonAppChildCheck = .refuseAll
    ) -> DaemonPeerCheck {
        let daemon = appDaemon
        let jobCheck = DaemonJobCheck(dataDir: appDataDir, lookup: job) { pid in
            pid == 4242 || pid == 5151 ? daemon : "/bin/bash"
        }
        return DaemonPeerCheck(
            policy: .signed(teamId: "ABCDE12345", signingId: "fondationd"), lockHolder: lockHolder,
            daemonJob: jobCheck, appChild: appChild
        ) { peer, _ in
            // Two signed daemons (4242 the app's, 5151 a second one on another data directory).
            peer.pid == 4242 || peer.pid == 5151
                ? PeerCode(signatureValid: true, signingId: "fondationd", verifiedTeamId: "ABCDE12345", executablePath: daemon)
                : PeerCode(signatureValid: true, signingId: "com.apple.bash", verifiedTeamId: nil, executablePath: "/bin/bash")
        }
    }

    func router(
        _ f: FixtureDB, _ rec: RecordingRunner, state: HelperState = HelperState(),
        check: DaemonPeerCheck = MessagesRequestsTests.mockCheck
    ) -> RequestRouter {
        RequestRouter(
            backend: NoBackend(), state: state, auth: .token({ "tok" }),
            extra: requests(f, rec).routerHandler, peerCheck: check)
    }

    /// Final review I2: a signed fondationd is served only if it holds the app daemon's
    /// `daemon.lock`. Holder == peer: served. Another pid, no holder, a missing lock file:
    /// `daemon_lock`, nothing read or sent.
    @Test func onlyTheLockHolderIsServed() async throws {
        let f = try FixtureDB()
        try f.insert(rowid: 5)
        let rec = RecordingRunner()
        let secondDaemon = ConnectionPeer(pid: 5151, auditToken: Array(repeating: 3, count: 8))
        let served = try decode(await router(f, rec).handle(line: Self.pollLine, peer: Self.daemonPeer))
        #expect(served.ok)
        let missing = NSTemporaryDirectory() + "fondation-no-such-dir-\(UUID().uuidString)/daemon.lock"
        let refusals: [(DaemonPeerCheck, ConnectionPeer)] = [
            (Self.mockCheck, secondDaemon),
            (Self.peerCheck(lockHolder: { 5151 }), Self.daemonPeer),
            (Self.peerCheck(lockHolder: { nil }), Self.daemonPeer),
            (Self.peerCheck(lockHolder: { DaemonLockFile.holder(path: missing) }), Self.daemonPeer),
        ]
        for (check, peer) in refusals {
            for line in [Self.pollLine, Self.sendLine] {
                let reply = try decode(await router(f, rec, check: check).handle(line: line, peer: peer))
                #expect(reply.error == HelperErrorBody(code: .permissionMissing, message: "daemon_lock"))
                #expect(reply.result == nil)
            }
        }
        #expect(rec.calls.isEmpty)
        // A bot shell is still refused as not the daemon, even when it holds the lock.
        let shell = try decode(await router(f, rec, check: Self.peerCheck(lockHolder: { 777 }))
            .handle(line: Self.pollLine, peer: Self.shellPeer))
        #expect(shell.error?.message == "daemon_only")
    }

    /// Review of d102bf9, I1 (maintainer ruling, launchd pid): the lock holder must also be the
    /// process of the launchd job `com.ultra.fondation.daemon`, running an app's fondationd on
    /// the app's data directory. The rename attack (a second daemon's locked file moved over
    /// the real `daemon.lock`, so the second daemon is the holder) is refused: the job's pid is
    /// still the app daemon's. Job missing, not running, another data directory or another
    /// program: `daemon_job`, nothing read or sent.
    @Test func onlyTheDaemonJobIsServed() async throws {
        let f = try FixtureDB()
        try f.insert(rowid: 5)
        let rec = RecordingRunner()
        let secondDaemon = ConnectionPeer(pid: 5151, auditToken: Array(repeating: 3, count: 8))
        let served = try decode(await router(f, rec).handle(line: Self.pollLine, peer: Self.daemonPeer))
        #expect(served.ok)
        let elsewhere = Self.appRoot + "/elsewhere"
        let refusals: [(DaemonPeerCheck, ConnectionPeer)] = [
            // Rename attack: the second daemon holds the lock on the real path.
            (Self.peerCheck(lockHolder: { 5151 }), secondDaemon),
            // Its own launchd job is not the app's: still the app daemon's pid in the job.
            (Self.peerCheck(lockHolder: { 4242 }, job: { Self.appJob(pid: 5151) }), Self.daemonPeer),
            (Self.peerCheck(lockHolder: { 4242 }, job: { nil }), Self.daemonPeer),
            (Self.peerCheck(lockHolder: { 4242 }, job: { Self.appJob(pid: nil, state: "not running") }), Self.daemonPeer),
            (Self.peerCheck(lockHolder: { 4242 }, job: { Self.appJob(dataDir: elsewhere) }), Self.daemonPeer),
            (Self.peerCheck(lockHolder: { 4242 }, job: {
                LaunchdJobInfo(state: "running", pid: 4242, program: "/bin/bash", arguments: ["/bin/bash"])
            }), Self.daemonPeer),
            // Unparsable launchctl output gives no job.
            (Self.peerCheck(lockHolder: { 4242 }, job: {
                LaunchdJobInfo.parse(launchctlPrint: "garbage", target: "gui/503/com.ultra.fondation.daemon")
            }), Self.daemonPeer),
        ]
        for (check, peer) in refusals {
            for line in [Self.pollLine, Self.sendLine] {
                let reply = try decode(await router(f, rec, check: check).handle(line: line, peer: peer))
                #expect(reply.error == HelperErrorBody(code: .permissionMissing, message: "daemon_job"))
                #expect(reply.result == nil)
            }
        }
        #expect(rec.calls.isEmpty)
        // The send works for the job's process.
        let send = try decode(await router(f, rec).handle(line: Self.sendLine, peer: Self.daemonPeer))
        #expect(send.ok)
        #expect(rec.calls.count == 1)
    }

    /// Final review 2, I1 (maintainer ruling): with "Keep reachable" off there is no launchd job,
    /// and the app's own child daemon is served (poll and send) when its parent is the signed
    /// app and it runs on the app's data directory. A parent of another team or identifier, a
    /// child without `--data-dir` (Debug), or unreadable arguments: `daemon_job`, nothing read
    /// or sent. The lock is still required.
    @Test func theAppsOwnChildIsServed() async throws {
        let f = try FixtureDB()
        try f.insert(rowid: 5)
        let rec = RecordingRunner()
        // The connection's audit token names pid 4242 (word 5) with the pid version the
        // lookups give (word 7).
        let peer = ConnectionPeer(pid: 4242, auditToken: [501, 501, 20, 501, 20, 4242, 1, 9])
        let child = Self.peerCheck(lockHolder: { 4242 }, job: { nil }, appChild: Self.appChild())
        let poll = try decode(await router(f, rec, check: child).handle(line: Self.pollLine, peer: peer))
        #expect(poll.ok)
        let send = try decode(await router(f, rec, check: child).handle(line: Self.sendLine, peer: peer))
        #expect(send.ok)
        #expect(rec.calls.count == 1)

        let otherTeam = PeerCode(
            signatureValid: true, signingId: "com.ultra.fondation.mac", verifiedTeamId: "ZZZZZ99999",
            executablePath: Self.appRoot + "/Fondation.app")
        let otherId = PeerCode(
            signatureValid: true, signingId: "com.example.other", verifiedTeamId: "ABCDE12345",
            executablePath: Self.appRoot + "/Fondation.app")
        let refused: [DaemonAppChildCheck] = [
            Self.appChild(parent: nil),
            Self.appChild(parent: otherTeam),
            Self.appChild(parent: otherId),
            Self.appChild(arguments: [Self.appDaemon, "up", "--port", "7433"]),
            Self.appChild(arguments: [Self.appDaemon, "up", "--data-dir", Self.appRoot + "/elsewhere"]),
            Self.appChild(arguments: nil),
            // The right parent, but the app never registered it (a shell the app started
            // whose startup file execs fondationd).
            Self.appChild(registered: false),
        ]
        for appChild in refused {
            let check = Self.peerCheck(lockHolder: { 4242 }, job: { nil }, appChild: appChild)
            for line in [Self.pollLine, Self.sendLine] {
                let reply = try decode(await router(f, rec, check: check).handle(line: line, peer: peer))
                #expect(reply.error == HelperErrorBody(code: .permissionMissing, message: "daemon_job"))
            }
        }
        // The app child without the lock: still `daemon_lock`.
        let noLock = Self.peerCheck(lockHolder: { nil }, job: { nil }, appChild: Self.appChild())
        let reply = try decode(await router(f, rec, check: noLock).handle(line: Self.pollLine, peer: peer))
        #expect(reply.error?.message == "daemon_lock")
        #expect(rec.calls.count == 1)
    }

    static let pollLine =
        #"{"id":"r9","token":"tok","tool":"imessage_poll","args":{"afterRowid":null},"workspace":{"kind":"session"}}"#
    static let sendLine =
        #"{"id":"r10","token":"tok","tool":"imessage_send","args":{"handle":"+33612345678","text":"Saved."},"workspace":{"kind":"session"}}"#

    /// Served to the daemon, never through the backend; wrong token refused first.
    @Test func routerServesTheDaemon() async throws {
        let f = try FixtureDB()
        try f.insert(rowid: 5)
        let rec = RecordingRunner()
        let r = router(f, rec)
        let poll = try decode(await r.handle(line: Self.pollLine, peer: Self.daemonPeer))
        #expect(poll.ok)
        #expect(poll.id == "r9")
        #expect(poll.result?["maxRowid"] == .int(5))
        #expect(poll.durationMs != nil)
        let send = try decode(await r.handle(line: Self.sendLine, peer: Self.daemonPeer))
        #expect(send.ok)
        #expect(rec.calls.count == 1)
        let bad = try decode(await r.handle(line:
            #"{"id":"r11","token":"nope","tool":"imessage_send","args":{"handle":"+33612345678","text":"x"}}"#,
            peer: Self.daemonPeer))
        #expect(bad.error?.code == "unauthorized")
        #expect(rec.calls.count == 1)

        // Errors keep the protocol codes.
        let denied = RequestRouter(
            backend: NoBackend(), state: HelperState(), auth: .token({ "tok" }),
            extra: requests(f, RecordingRunner(status: 1, stderr: "x (-1743)")).routerHandler,
            peerCheck: Self.mockCheck)
        let d = try decode(await denied.handle(line: Self.sendLine, peer: Self.daemonPeer))
        #expect(d.error == HelperErrorBody(code: .permissionMissing, message: "automation_messages"))
    }

    /// Review Minor 6 ruling: a process holding the token but not the daemon (a bot shell),
    /// a connection with no peer and the stdio transport get a fixed refusal; nothing is read
    /// or sent. The twelve tools are unchanged for that peer.
    @Test func otherPeersAreRefused() async throws {
        let f = try FixtureDB()
        try f.insert(rowid: 5)
        let rec = RecordingRunner()
        let r = router(f, rec)
        for peer in [Self.shellPeer, nil] {
            for line in [Self.pollLine, Self.sendLine] {
                let reply = try decode(await r.handle(line: line, peer: peer))
                #expect(reply.error == HelperErrorBody(code: .permissionMissing, message: "daemon_only"))
                #expect(reply.result == nil)
            }
        }
        #expect(rec.calls.isEmpty)
        // Default check (stdio, tests): refuses everyone, even the daemon's identity.
        let stdio = RequestRouter(
            backend: NoBackend(), state: HelperState(), auth: .stdioNoToken,
            extra: requests(f, rec).routerHandler)
        let s = try decode(await stdio.handle(line:
            #"{"id":"r9","token":"","tool":"imessage_poll","args":{"afterRowid":null}}"#, peer: Self.daemonPeer))
        #expect(s.error?.message == "daemon_only")
        // A computer tool from the same peer is still judged as before (here: the stop).
        let state = HelperState()
        await state.setStopped(true)
        let click = try decode(await router(f, rec, state: state).handle(line:
            #"{"id":"r12","token":"tok","tool":"click","args":{"x":1,"y":2}}"#, peer: Self.shellPeer))
        #expect(click.error?.code == "stopped")
    }

    /// The global stop refuses `imessage_send` (also a pending Stop), never `imessage_poll`.
    @Test func stopRefusesSendButNotPoll() async throws {
        let f = try FixtureDB()
        try f.insert(rowid: 5)
        let rec = RecordingRunner()
        let state = HelperState()
        await state.setStopped(true)
        let r = router(f, rec, state: state)
        let poll = try decode(await r.handle(line: Self.pollLine, peer: Self.daemonPeer))
        #expect(poll.ok)
        let send = try decode(await r.handle(line: Self.sendLine, peer: Self.daemonPeer))
        #expect(send.error == HelperErrorBody(code: .stopped, message: "bots are stopped"))
        #expect(rec.calls.isEmpty)
        await state.setStopped(false)
        #expect(try decode(await r.handle(line: Self.sendLine, peer: Self.daemonPeer)).ok)
        #expect(rec.calls.count == 1)
    }

    /// Plan decision 10: `imessage_*` are not `fondation-computer` tools. They are not in the
    /// twelve tools the daemon lists to a model (`HelperTools.all` mirrors
    /// `computer_tool_specs()`), nor control requests, and a router without the Messages
    /// handler (any other helper build) answers "unknown tool".
    @Test func notComputerTools() async throws {
        for name in MessagesRequests.tools {
            #expect(!HelperTools.all.contains(name))
            #expect(!HelperTools.control.contains(name))
            #expect(name.hasPrefix("imessage_"))
        }
        #expect(MessagesRequests.tools == ["imessage_poll", "imessage_send"])
        let plain = RequestRouter(backend: NoBackend(), state: HelperState(), auth: .token({ "tok" }))
        let r = try decode(await plain.handle(line:
            #"{"id":"r9","token":"tok","tool":"imessage_poll","args":{"afterRowid":null}}"#))
        #expect(r.error == HelperErrorBody(code: .invalidArgs, message: "unknown tool"))
        // And the Messages handler never answers for one of the twelve tools.
        let f = try FixtureDB()
        let handler = requests(f).routerHandler
        let ctx = RequestRouter.ExtraContext(
            fromDaemon: true, stopped: false, holdsDaemonLock: true, isAppDaemon: true)
        for tool in HelperTools.all + Array(HelperTools.control) + ["IMESSAGE_SEND", "imessage_send ", "imessage"] {
            #expect(await handler(tool, .emptyObject, ctx) == nil)
        }
    }

    func decode(_ line: String) throws -> HelperResponse {
        try JSONDecoder().decode(HelperResponse.self, from: Data(line.utf8))
    }
}

/// A backend that fails the test if the router ever reaches it.
struct NoBackend: ToolBackend {
    func run(tool: String, args: JSONValue) async throws -> ToolOutput {
        Issue.record("backend reached for \(tool)")
        return ToolOutput(result: .emptyObject)
    }

    func status() async -> HelperStatusDTO {
        Issue.record("backend status reached")
        return HelperStatusDTO()
    }

    func inspect(tool: String, args: JSONValue) async -> InspectDTO {
        Issue.record("backend inspect reached")
        return InspectDTO()
    }
}
