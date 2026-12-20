import Darwin
import Foundation
import os

/// The launchd job of the app daemon, as `launchctl print gui/<uid>/<label>` shows it.
///
/// The Mac app installs the job `com.ultra.fondation.daemon` (`KeepReachableAgent.swift`) with
/// `ProgramArguments = [<app>/Contents/Helpers/fondationd, up, --port, N, --data-dir, <dir>]`
/// and no `Program` key, so launchd shows `program` equal to the first argument
/// (`inferred program`).
public struct LaunchdJobInfo: Sendable, Equatable {
    /// `state = ...` (`running`, `not running`, ...).
    public var state: String
    /// `pid = ...`, absent when the job has no process.
    public var pid: pid_t?
    /// `program = ...`.
    public var program: String
    /// The lines of `arguments = { ... }`, in order.
    public var arguments: [String]

    public init(state: String, pid: pid_t?, program: String, arguments: [String]) {
        self.state = state
        self.pid = pid
        self.program = program
        self.arguments = arguments
    }

    /// `state = running` with a pid.
    public var isRunning: Bool {
        guard state == "running", let pid else { return false }
        return pid > 0
    }

    /// The value of the one `--data-dir` option (`--data-dir X` or `--data-dir=X`), `nil` when
    /// it is absent, given twice or has no value. Without it `fondationd` uses
    /// `~/.fondation/userdata`, which is not the app's data directory.
    public var dataDirArgument: String? { Self.dataDirArgument(in: arguments) }

    /// The one `--data-dir` of an argument vector whose first element is the program (never
    /// read as an option). `nil` when it is absent, given twice (in either form) or empty.
    public static func dataDirArgument(in arguments: [String]) -> String? {
        var found: [String] = []
        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "--data-dir" {
                guard i + 1 < arguments.count else { return nil }
                found.append(arguments[i + 1])
                i += 2
                continue
            }
            if arg.hasPrefix("--data-dir=") {
                found.append(String(arg.dropFirst("--data-dir=".count)))
            }
            i += 1
        }
        guard found.count == 1, let dir = found.first, !dir.isEmpty else { return nil }
        return dir
    }

    /// Parses the output of `launchctl print <target>`. Only the top level keys count (one tab
    /// of indentation): nested blocks (`resource coalition`, `event triggers`, ...) have keys of
    /// the same names. `nil` (refused) when the first line is not `<target> = {`, the output
    /// does not end with `}`, `state`, `program` or `arguments` is missing, a top level key
    /// appears twice, a block is not closed, or `pid` is not a number.
    public static func parse(launchctlPrint text: String, target: String) -> LaunchdJobInfo? {
        var lines = text.components(separatedBy: "\n")
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        guard lines.count >= 2, lines.first == "\(target) = {", lines.last == "}" else { return nil }
        let body = lines[1..<(lines.count - 1)]

        var values: [String: String] = [:]
        var arguments: [String]?
        var seen = Set<String>()
        var iterator = body.makeIterator()
        while let line = iterator.next() {
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t") else {
                // A deeper line outside a block, or a line with no indentation: not launchctl.
                if line.isEmpty { continue }
                return nil
            }
            let content = line.dropFirst()
            guard let sep = content.range(of: " = ") else { continue }
            let key = String(content[content.startIndex..<sep.lowerBound])
            let value = String(content[sep.upperBound...])
            guard seen.insert(key).inserted else { return nil }
            if value == "{" {
                var block: [String] = []
                var closed = false
                while let inner = iterator.next() {
                    if inner == "\t}" {
                        closed = true
                        break
                    }
                    block.append(inner)
                }
                guard closed else { return nil }
                if key == "arguments" {
                    var args: [String] = []
                    for item in block {
                        guard item.hasPrefix("\t\t") else { return nil }
                        args.append(String(item.dropFirst(2)))
                    }
                    arguments = args
                }
            } else {
                values[key] = value
            }
        }
        guard let state = values["state"], let program = values["program"], !program.isEmpty,
            let arguments, !arguments.isEmpty
        else { return nil }
        var pid: pid_t?
        if let raw = values["pid"] {
            guard let n = pid_t(raw), n > 0 else { return nil }
            pid = n
        }
        return LaunchdJobInfo(state: state, pid: pid, program: program, arguments: arguments)
    }
}

/// Reads a launchd job with `/bin/launchctl print` (no private API). Nothing is cached: every
/// call runs `launchctl` again.
public enum LaunchdJob {
    /// `KeepReachableAgent.label` (Mac app) and `AGENT_LABEL` (`fondation-remote/src/host_app.rs`).
    public static let daemonLabel = "com.ultra.fondation.daemon"
    public static let launchctlPath = "/bin/launchctl"
    /// Longest wait for `launchctl print`; it answers in milliseconds.
    public static let timeout: TimeInterval = 2
    /// Larger outputs are refused (the daemon job prints about 2 KB).
    public static let maxOutputBytes = 256 * 1024

    /// `gui/<uid>/<label>`.
    public static func target(uid: uid_t = getuid(), label: String = daemonLabel) -> String {
        "gui/\(uid)/\(label)"
    }

    /// The job as launchd shows it now, `nil` when it is absent (`launchctl` exits 113), when
    /// `launchctl` fails, times out or prints something the parser refuses.
    public static func current(uid: uid_t = getuid(), label: String = daemonLabel) -> LaunchdJobInfo? {
        read(
            target: target(uid: uid, label: label),
            run: { run(launchctlPath, $0, timeout: timeout, maxBytes: maxOutputBytes) },
            onUnreadable: DaemonPeerLog.jobUnreadable)
    }

    /// `run` gives the output of `launchctl <arguments>` (`nil`: absent job, failure, timeout).
    /// Output that `launchctl` printed with exit status 0 but the parser refuses (a macOS
    /// update that changed the layout, for example) calls `onUnreadable` and is refused.
    static func read(
        target: String, run: ([String]) -> String?, onUnreadable: () -> Void
    ) -> LaunchdJobInfo? {
        guard let out = run(["print", target]) else { return nil }
        guard let job = LaunchdJobInfo.parse(launchctlPrint: out, target: target) else {
            onUnreadable()
            return nil
        }
        return job
    }

    /// Runs `executable` with `arguments`, no stdin, stderr discarded. Returns its stdout when it
    /// exits with 0 within `timeout` and prints at most `maxBytes` of UTF-8; otherwise kills it
    /// and returns `nil`.
    public static func run(
        _ executable: String, _ arguments: [String], timeout: TimeInterval, maxBytes: Int
    ) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        let reader = pipe.fileHandleForReading
        let collected = OutputBox()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                if !collected.append(chunk, max: maxBytes) { break }
            }
            readDone.signal()
        }
        let deadline = DispatchTime.now() + timeout
        guard exited.wait(timeout: deadline) == .success,
            readDone.wait(timeout: deadline) == .success
        else {
            let pid = process.processIdentifier
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + 0.5) == .timedOut { kill(pid, SIGKILL) }
            }
            return nil
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0,
            let data = collected.data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Output of a child, filled by one reader thread. `data` is `nil` once it overflowed.
private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var overflow = false

    /// False (stop reading) once more than `max` bytes came.
    func append(_ chunk: Data, max: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        if buffer.count > max { overflow = true }
        return !overflow
    }

    var data: Data? {
        lock.lock()
        defer { lock.unlock() }
        return overflow ? nil : buffer
    }
}

/// Log events of the daemon peer checks. Fixed event names, never a field: no path, no
/// argument, no environment, no output of `launchctl`.
enum DaemonPeerLog {
    private static let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "daemon-peer")

    /// `launchctl print` of the daemon job exited 0 but its output could not be parsed: every
    /// `imessage_*` request from the launchd daemon is refused until the parser follows the
    /// new layout (docs/bots/proofs/p3.md, section 2.4).
    @Sendable static func jobUnreadable() {
        log.error("daemon_job_unreadable")
    }
}

/// The executable of a running process (`proc_pidpath`), `nil` when the kernel does not say.
public enum ProcessPath {
    public static func of(pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard n > 0, Int(n) <= buffer.count else { return nil }
        return String(decoding: buffer.prefix(Int(n)), as: UTF8.self)
    }
}

/// Final review I2 follow-up (maintainer ruling, launchd pid): the peer must be the process of the
/// launchd job `com.ultra.fondation.daemon` in `gui/<uid>`, running the `fondationd` of an app
/// bundle on the app's data directory.
///
/// Accepted only when all hold, looked up at every call (nothing cached):
/// - the job exists, is running, and its pid is the socket peer's pid;
/// - its `program` is `<X>.app/Contents/Helpers/fondationd` and is its first argument;
/// - that program, with symlinks resolved, is the peer's executable seen by the kernel
///   (`proc_pidpath`) and the executable of the peer's checked signature (audit token);
/// - its one `--data-dir` resolves to `dataDir` (`~/Library/Application Support/Fondation`);
///   absent, the daemon would use `~/.fondation/userdata`, so it is refused.
public struct DaemonJobCheck: Sendable {
    /// The app daemon's data directory the job must name.
    public let dataDir: String
    private let lookup: @Sendable () -> LaunchdJobInfo?
    private let executablePath: @Sendable (pid_t) -> String?

    public init(
        dataDir: String,
        lookup: @escaping @Sendable () -> LaunchdJobInfo?,
        executablePath: @escaping @Sendable (pid_t) -> String? = { ProcessPath.of(pid: $0) }
    ) {
        self.dataDir = dataDir
        self.lookup = lookup
        self.executablePath = executablePath
    }

    /// Refuses every peer (no lookup).
    public static let refuseAll = DaemonJobCheck(dataDir: "", lookup: { nil }, executablePath: { _ in nil })

    /// The real lookup: `launchctl print gui/<uid>/com.ultra.fondation.daemon`.
    public static func system(dataDir: String) -> DaemonJobCheck {
        DaemonJobCheck(dataDir: dataDir, lookup: { LaunchdJob.current() })
    }

    /// `signedExecutable`: the executable path of the peer's validated signature.
    public func accepts(peerPid: pid_t, signedExecutable: String?) -> Bool {
        guard !dataDir.isEmpty, peerPid > 0, let job = lookup(), job.isRunning, job.pid == peerPid
        else { return false }
        guard job.arguments.first == job.program, let program = Self.canonical(job.program),
            Self.isAppDaemon(program)
        else { return false }
        guard let live = executablePath(peerPid).flatMap(Self.canonical), live == program,
            let signed = signedExecutable.flatMap(Self.canonical), signed == program
        else { return false }
        guard let dir = job.dataDirArgument, let jobDir = Self.canonical(dir),
            let expected = Self.canonical(dataDir), jobDir == expected
        else { return false }
        return true
    }

    /// `<X>.app/Contents/Helpers/fondationd`.
    static func isAppDaemon(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let helpers = url.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        return url.lastPathComponent == DaemonPeerPolicy.daemonExecutableName
            && helpers.lastPathComponent == "Helpers"
            && contents.lastPathComponent == "Contents"
            && contents.deletingLastPathComponent().lastPathComponent.hasSuffix(".app")
    }

    /// `realpath`: absolute, symlinks resolved, the path must exist. `nil` for a relative path
    /// (the job's working directory would decide it).
    static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
