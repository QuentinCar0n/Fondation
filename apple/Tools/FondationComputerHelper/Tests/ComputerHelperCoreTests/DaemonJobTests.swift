import Darwin
import Foundation
import Testing

@testable import ComputerHelperCore

/// A fake app bundle (`<tmp>/Fondation.app/Contents/Helpers/fondationd`) and data directory on
/// disk: the job check resolves real paths with `realpath`.
struct FakeDaemonApp: Sendable {
    let root: String
    let daemon: String
    let dataDir: String
    let otherDir: String

    init() {
        let base = NSTemporaryDirectory() + "fondation-job-\(UUID().uuidString)"
        let helpers = base + "/Fondation.app/Contents/Helpers"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: helpers, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/Application Support/Fondation", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: base + "/other", withIntermediateDirectories: true)
        fm.createFile(atPath: helpers + "/fondationd", contents: Data("x".utf8))
        root = DaemonJobCheck.canonical(base) ?? base
        daemon = root + "/Fondation.app/Contents/Helpers/fondationd"
        dataDir = root + "/Application Support/Fondation"
        otherDir = root + "/other"
    }

    /// The job the Mac app installs, running as `pid`.
    func job(pid: pid_t? = 4242, state: String = "running", program: String? = nil, dataDir: String? = nil)
        -> LaunchdJobInfo
    {
        let program = program ?? daemon
        return LaunchdJobInfo(
            state: state, pid: pid, program: program,
            arguments: [program, "up", "--port", "50338", "--data-dir", dataDir ?? self.dataDir])
    }

    /// `lookup` gives the job; the kernel says peer 4242 and 5151 run this app's daemon.
    func check(_ lookup: @escaping @Sendable () -> LaunchdJobInfo?) -> DaemonJobCheck {
        let daemon = daemon
        return DaemonJobCheck(dataDir: dataDir, lookup: lookup) { pid in
            pid == 4242 || pid == 5151 ? daemon : "/bin/bash"
        }
    }
}

struct DaemonJobTests {
    static let target = "gui/501/com.ultra.fondation.daemon"

    /// Real output of `launchctl print gui/501/com.ultra.fondation.daemon` on Quentin's Mac
    /// (2026-12-16, read only), app daemon pid 73026.
    static let daemonSample = ([
        "gui/501/com.ultra.fondation.daemon = {",
        "\tactive count = 1",
        "\tpath = /Users/quentin/Library/LaunchAgents/com.ultra.fondation.daemon.plist",
        "\ttype = LaunchAgent",
        "\tstate = running",
        "",
        "\tprogram = /Applications/Fondation.app/Contents/Helpers/fondationd",
        "\targuments = {",
        "\t\t/Applications/Fondation.app/Contents/Helpers/fondationd",
        "\t\tup",
        "\t\t--port",
        "\t\t50338",
        "\t\t--data-dir",
        "\t\t/Users/quentin/Library/Application Support/Fondation",
        "\t}",
        "",
        "\tworking directory = /Users/quentin",
        "",
        "\tstdout path = /Users/quentin/Library/Application Support/Fondation/fondationd.log",
        "\tstderr path = /Users/quentin/Library/Application Support/Fondation/fondationd.log",
        "\tinherited environment = {",
        "\t\tSSH_AUTH_SOCK => /var/run/com.apple.launchd.xKbF3kbSkR/Listeners",
        "\t}",
        "",
        "\tdefault environment = {",
        "\t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin",
        "\t}",
        "",
        "\tenvironment = {",
        "\t\tOSLogRateLimit => 64",
        "\t\tFONDATION_EMBEDDED => 1",
        "\t\tFONDATION_LAUNCHED_BY => agent",
        "\t\tXPC_SERVICE_NAME => com.ultra.fondation.daemon",
        "\t}",
        "",
        "\tdomain = gui/501 [100024]",
        "\tasid = 100024",
        "\tminimum runtime = 5",
        "\texit timeout = 30",
        "\truns = 20",
        "\tpid = 73026",
        "\timmediate reason = inefficient",
        "\tforks = 712",
        "\texecs = 1",
        "\tinitialized = 1",
        "\ttrampolined = 1",
        "\tstarted suspended = 0",
        "\tproxy started suspended = 0",
        "\tchecked allocations = 0 (queried = 1)",
        "\tchecked allocations reason = no host",
        "\tchecked allocations flags = 0x0",
        "\tlast exit code = 0",
        "",
        "\tresource coalition = {",
        "\t\tID = 12617",
        "\t\ttype = resource",
        "\t\tstate = active",
        "\t\tactive count = 1",
        "\t\tname = com.ultra.fondation.daemon",
        "\t}",
        "",
        "\tjetsam coalition = {",
        "\t\tID = 12618",
        "\t\ttype = jetsam",
        "\t\tstate = active",
        "\t\tactive count = 1",
        "\t\tname = com.ultra.fondation.daemon",
        "\t}",
        "",
        "\tspawn type = interactive (4)",
        "\tjetsam priority = 40",
        "\tjetsam memory limit (active) = (unlimited)",
        "\tjetsam memory limit (inactive) = (unlimited)",
        "\tjetsamproperties category = daemon",
        "\tjetsam thread limit = 32",
        "\tcpumon = default",
        "\tjob state = running",
        "\tsanitizer flags = 0x0",
        "",
        "\tproperties = keepalive | runatload | inferred program",
        "}",
    ] as [String]).joined(separator: "\n") + "\n"

    /// Real output for a loaded job that is not running (`com.ultra.fondation.t3watch`, a
    /// weekly agent): no `pid` line, nested `state = active` in its coalitions.
    static let notRunningSample = ([
        "gui/501/com.ultra.fondation.t3watch = {",
        "\tactive count = 0",
        "\tpath = /Users/quentin/Library/LaunchAgents/com.ultra.fondation.t3watch.plist",
        "\ttype = LaunchAgent",
        "\tstate = not running",
        "",
        "\tprogram = /Users/quentin/Applications/Fondation T3 Watch.app/Contents/MacOS/applet",
        "\targuments = {",
        "\t\t/Users/quentin/Applications/Fondation T3 Watch.app/Contents/MacOS/applet",
        "\t}",
        "",
        "\tstdout path = /Users/quentin/Library/Logs/fondation-t3watch.log",
        "\tstderr path = /Users/quentin/Library/Logs/fondation-t3watch.log",
        "\tinherited environment = {",
        "\t\tSSH_AUTH_SOCK => /var/run/com.apple.launchd.xKbF3kbSkR/Listeners",
        "\t}",
        "",
        "\tdefault environment = {",
        "\t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin",
        "\t}",
        "",
        "\tenvironment = {",
        "\t\tOSLogRateLimit => 64",
        "\t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
        "\t\tXPC_SERVICE_NAME => com.ultra.fondation.t3watch",
        "\t}",
        "",
        "\tdomain = gui/501 [100024]",
        "\tasid = 100024",
        "\tminimum runtime = 10",
        "\texit timeout = 5",
        "\truns = 1",
        "\tlast exit code = 0",
        "",
        "\tevent triggers = {",
        "\t\tcom.ultra.fondation.t3watch.268435479 => {",
        "\t\t\tkeepalive = 0",
        "\t\t\tservice = com.ultra.fondation.t3watch",
        "\t\t\tstream = com.apple.launchd.calendarinterval",
        "\t\t\tmonitor = com.apple.UserEventAgent-Aqua",
        "\t\t\tdescriptor = {",
        "\t\t\t\t\"Minute\" => 0",
        "\t\t\t\t\"Hour\" => 9",
        "\t\t\t\t\"Weekday\" => 1",
        "\t\t\t}",
        "\t\t}",
        "\t}",
        "",
        "\tevent channels = {",
        "\t\t\"com.apple.launchd.calendarinterval\" = {",
        "\t\t\tport = 0x15796b",
        "\t\t\tactive = 0",
        "\t\t\tmanaged = 1",
        "\t\t\treset = 0",
        "\t\t\thide = 0",
        "\t\t\twatching = 1",
        "\t\t}",
        "\t}",
        "",
        "\tresource coalition = {",
        "\t\tID = 8190",
        "\t\ttype = resource",
        "\t\tstate = active",
        "\t\tactive count = 1",
        "\t\tname = com.ultra.fondation.t3watch",
        "\t}",
        "",
        "\tjetsam coalition = {",
        "\t\tID = 8191",
        "\t\ttype = jetsam",
        "\t\tstate = active",
        "\t\tactive count = 1",
        "\t\tname = com.ultra.fondation.t3watch",
        "\t}",
        "",
        "\tspawn type = background (5)",
        "\tjetsam priority = 40",
        "\tjetsam memory limit (active) = (unlimited)",
        "\tjetsam memory limit (inactive) = (unlimited)",
        "\tjetsamproperties category = daemon",
        "\tjetsam thread limit = 32",
        "\tcpumon = default",
        "\tjob state = exited",
        "\tsanitizer flags = 0x0",
        "",
        "\tproperties = low priority i/o | inferred program",
        "}",
    ] as [String]).joined(separator: "\n") + "\n"

    @Test func parsesTheRealDaemonJob() throws {
        let job = try #require(LaunchdJobInfo.parse(launchctlPrint: Self.daemonSample, target: Self.target))
        #expect(job.state == "running")
        #expect(job.pid == 73026)
        #expect(job.isRunning)
        #expect(job.program == "/Applications/Fondation.app/Contents/Helpers/fondationd")
        #expect(job.arguments == [
            "/Applications/Fondation.app/Contents/Helpers/fondationd", "up", "--port", "50338",
            "--data-dir", "/Users/quentin/Library/Application Support/Fondation",
        ])
        #expect(job.dataDirArgument == "/Users/quentin/Library/Application Support/Fondation")
        #expect(DaemonJobCheck.isAppDaemon(job.program))
        // The target must be the one asked for.
        #expect(LaunchdJobInfo.parse(launchctlPrint: Self.daemonSample, target: "gui/502/com.ultra.fondation.daemon") == nil)
    }

    @Test func parsesARealJobThatIsNotRunning() throws {
        let target = "gui/501/com.ultra.fondation.t3watch"
        let job = try #require(LaunchdJobInfo.parse(launchctlPrint: Self.notRunningSample, target: target))
        #expect(job.state == "not running")
        #expect(job.pid == nil)
        #expect(!job.isRunning)
        #expect(job.arguments.count == 1)
        #expect(job.dataDirArgument == nil)
    }

    @Test func refusesUnparsableOutput() {
        let lines = Self.daemonSample.components(separatedBy: "\n")
        func without(_ prefix: String) -> String {
            lines.filter { !$0.hasPrefix(prefix) }.joined(separator: "\n")
        }
        func inserting(_ line: String, after prefix: String) -> String {
            var out: [String] = []
            for l in lines {
                out.append(l)
                if l.hasPrefix(prefix) { out.append(line) }
            }
            return out.joined(separator: "\n")
        }
        let bad: [String] = [
            "",
            "Bad request.\nCould not find service \"com.ultra.fondation.daemon\" in domain for user gui: 501\n",
            String(Self.daemonSample.dropLast(2)),  // no closing brace
            without("\tstate = "),
            without("\tprogram = "),
            lines.filter { !$0.hasPrefix("\targuments = {") }.joined(separator: "\n"),
            Self.daemonSample.replacingOccurrences(of: "\tpid = 73026", with: "\tpid = abc"),
            Self.daemonSample.replacingOccurrences(of: "\tpid = 73026", with: "\tpid = -1"),
            // A second top level pid (an argument with a newline could try to add one).
            inserting("\tpid = 666", after: "\tstate = "),
            inserting("\tprogram = /tmp/fondationd", after: "\tpath = "),
            // An argument line with one tab only, or an unclosed block.
            Self.daemonSample.replacingOccurrences(of: "\t\tup\n", with: "\tup\n"),
            lines.prefix(10).joined(separator: "\n") + "\n}\n",
        ]
        for text in bad {
            #expect(LaunchdJobInfo.parse(launchctlPrint: text, target: Self.target) == nil, "\(text.prefix(80))")
        }
        // Deeper blocks with the same key names do not count as top level keys.
        #expect(LaunchdJobInfo.parse(launchctlPrint: Self.daemonSample, target: Self.target)?.state == "running")
    }

    @Test func dataDirArgumentNeedsExactlyOneValue() {
        func job(_ args: [String]) -> LaunchdJobInfo {
            LaunchdJobInfo(state: "running", pid: 1, program: "/f", arguments: ["/f"] + args)
        }
        #expect(job(["up", "--data-dir", "/d"]).dataDirArgument == "/d")
        #expect(job(["up", "--data-dir=/d"]).dataDirArgument == "/d")
        #expect(job(["up"]).dataDirArgument == nil)
        #expect(job(["up", "--data-dir"]).dataDirArgument == nil)
        #expect(job(["up", "--data-dir="]).dataDirArgument == nil)
        #expect(job(["up", "--data-dir", "/d", "--data-dir", "/e"]).dataDirArgument == nil)
        #expect(job(["up", "--data-dir", "/d", "--data-dir=/d"]).dataDirArgument == nil)
        // The program path itself never counts.
        #expect(LaunchdJobInfo(state: "running", pid: 1, program: "--data-dir", arguments: ["--data-dir", "/d"])
            .dataDirArgument == nil)
    }

    @Test func jobPidWithTheRightProgramAndDataDirIsAccepted() {
        let app = FakeDaemonApp()
        let job = app.job()
        #expect(app.check { job }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        // `--data-dir=` form and a symlink to the data directory resolve to the same place.
        let link = app.root + "/link"
        #expect(symlink(app.dataDir, link) == 0)
        let viaLink = app.job(dataDir: link)
        #expect(app.check { viaLink }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        let eqForm = LaunchdJobInfo(
            state: "running", pid: 4242, program: app.daemon,
            arguments: [app.daemon, "up", "--data-dir=\(app.dataDir)"])
        #expect(app.check { eqForm }.accepts(peerPid: 4242, signedExecutable: app.daemon))
    }

    @Test func everyMismatchIsRefused() throws {
        let app = FakeDaemonApp()
        let good = app.job()
        // Another pid (a second signed daemon, for example the one whose locked daemon.lock
        // was renamed over the real one).
        #expect(!app.check { good }.accepts(peerPid: 5151, signedExecutable: app.daemon))
        // Job missing or unreadable.
        #expect(!app.check { nil }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        // Not running: no pid, or a state other than running.
        let noPid = app.job(pid: nil, state: "not running")
        #expect(!app.check { noPid }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        let exited = app.job(state: "exited")
        #expect(!app.check { exited }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        // Wrong data directory, absent, relative, missing on disk.
        for dir in [app.otherDir, "Application Support/Fondation", app.root + "/nope"] {
            let job = app.job(dataDir: dir)
            #expect(!app.check { job }.accepts(peerPid: 4242, signedExecutable: app.daemon), "\(dir)")
        }
        let noDir = LaunchdJobInfo(state: "running", pid: 4242, program: app.daemon, arguments: [app.daemon, "up"])
        #expect(!app.check { noDir }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        // Wrong program: not an app's Helpers/fondationd, or not what the peer runs.
        let loose = app.root + "/fondationd"
        FileManager.default.createFile(atPath: loose, contents: Data("x".utf8))
        let looseJob = app.job(program: loose)
        let looseCheck = DaemonJobCheck(dataDir: app.dataDir, lookup: { looseJob }) { _ in loose }
        #expect(!looseCheck.accepts(peerPid: 4242, signedExecutable: loose))
        let bash = app.job(program: "/bin/bash")
        #expect(!app.check { bash }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        // The kernel says the peer runs something else, or the signature names another file.
        let liar = DaemonJobCheck(dataDir: app.dataDir, lookup: { good }) { _ in "/bin/bash" }
        #expect(!liar.accepts(peerPid: 4242, signedExecutable: app.daemon))
        let noPath = DaemonJobCheck(dataDir: app.dataDir, lookup: { good }) { _ in nil }
        #expect(!noPath.accepts(peerPid: 4242, signedExecutable: app.daemon))
        #expect(!app.check { good }.accepts(peerPid: 4242, signedExecutable: "/bin/bash"))
        #expect(!app.check { good }.accepts(peerPid: 4242, signedExecutable: nil))
        // `program` differs from the first argument (a `Program` key the app never writes).
        let split = LaunchdJobInfo(
            state: "running", pid: 4242, program: app.daemon,
            arguments: ["/bin/sh", "up", "--data-dir", app.dataDir])
        #expect(!app.check { split }.accepts(peerPid: 4242, signedExecutable: app.daemon))
        // No data dir configured, or the refuse-all check: never.
        let empty = DaemonJobCheck(dataDir: "", lookup: { good }) { _ in app.daemon }
        #expect(!empty.accepts(peerPid: 4242, signedExecutable: app.daemon))
        #expect(!DaemonJobCheck.refuseAll.accepts(peerPid: 4242, signedExecutable: app.daemon))
    }

    /// `DaemonPeerCheck.isDaemonJob`: the signature must be valid and match the policy, then
    /// the job check runs with the signature's executable. The default refuses.
    @Test func peerCheckCombinesSignatureAndJob() {
        let app = FakeDaemonApp()
        let job = app.job()
        let peer = ConnectionPeer(pid: 4242, auditToken: Array(repeating: 1, count: 8))
        let signed = PeerCode(
            signatureValid: true, signingId: "fondationd", verifiedTeamId: "ABCDE12345",
            executablePath: app.daemon)
        let policy = DaemonPeerPolicy.signed(teamId: "ABCDE12345", signingId: "fondationd")
        func check(_ code: PeerCode?, policy: DaemonPeerPolicy = policy) -> DaemonPeerCheck {
            DaemonPeerCheck(policy: policy, lockHolder: { 4242 }, daemonJob: app.check { job }) { _, _ in code }
        }
        #expect(check(signed).isDaemonJob(peer))
        #expect(!check(signed).isDaemonJob(nil))
        var invalid = signed
        invalid.signatureValid = false
        #expect(!check(invalid).isDaemonJob(peer))
        #expect(!check(nil).isDaemonJob(peer))
        #expect(!check(signed, policy: .refuseAll).isDaemonJob(peer))
        // Without a job check (the default) nobody passes.
        let noJob = DaemonPeerCheck(policy: policy, lockHolder: { 4242 }) { _, _ in signed }
        #expect(!noJob.isDaemonJob(peer))
    }

    @Test func launchctlRunnerFailsClosed() {
        #expect(LaunchdJob.run("/bin/echo", ["hi"], timeout: 2, maxBytes: 100) == "hi\n")
        #expect(LaunchdJob.run("/usr/bin/false", [], timeout: 2, maxBytes: 100) == nil)
        #expect(LaunchdJob.run("/nonexistent/launchctl", [], timeout: 2, maxBytes: 100) == nil)
        // Too much output.
        #expect(LaunchdJob.run("/bin/echo", [String(repeating: "x", count: 500)], timeout: 2, maxBytes: 100) == nil)
        // Timeout: killed, nil, well before the child would finish.
        let start = Date()
        #expect(LaunchdJob.run("/bin/sleep", ["5"], timeout: 0.3, maxBytes: 100) == nil)
        #expect(Date().timeIntervalSince(start) < 3)
    }

    /// Read only: `launchctl print` of a label nobody uses is absent (exit 113), so refused.
    /// When this Mac has the app's job, the real lookup parses it.
    @Test func realLaunchctlLookup() {
        #expect(LaunchdJob.current(label: "com.ultra.fondation.no-such-job-\(UUID().uuidString)") == nil)
        #expect(LaunchdJob.target(uid: 501) == "gui/501/com.ultra.fondation.daemon")
        if FileManager.default.fileExists(
            atPath: NSHomeDirectory() + "/Library/LaunchAgents/\(LaunchdJob.daemonLabel).plist"),
            let job = LaunchdJob.current()
        {
            #expect(job.program.hasSuffix("/fondationd"))
            #expect(job.arguments.first == job.program)
        }
    }

    @Test func processPathOfThisProcess() throws {
        let me = try #require(ProcessPath.of(pid: getpid()))
        #expect(me.hasPrefix("/"))
        #expect(FileManager.default.isExecutableFile(atPath: me))
        #expect(ProcessPath.of(pid: 999_999) == nil)
    }
}
