import Foundation

public enum MessagesSendError: Error, Equatable, Sendable {
    /// The user has not allowed the helper to control Messages (AppleScript error -1743).
    case automationDenied
    /// Any other failure. The payload is fixed text (`osascript_error <number>`, `timeout`,
    /// `launch_failed`), never osascript's stderr, which can quote the handle.
    case messagesFailed(String)
}

/// Sends one iMessage through Messages.app with `osascript`.
///
/// The script source is a constant. The handle and the text reach it only as `argv` of its
/// `on run` handler, after `--`, so no value can change the script (no string interpolation
/// into AppleScript, no shell).
public struct MessagesSender: Sendable {
    public static let script = """
        on run argv
            set targetHandle to item 1 of argv
            set messageText to item 2 of argv
            tell application "Messages"
                set targetAccount to 1st account whose service type = iMessage
                send messageText to participant targetHandle of targetAccount
            end tell
        end run
        """

    /// Seconds before a hanging osascript is killed (the daemon waits 60 s per request).
    static let timeoutSeconds: Double = 45

    public typealias Runner = @Sendable ([String]) throws -> (status: Int32, stderr: String)

    private let run: Runner

    public init(run: @escaping Runner = MessagesSender.osascript) {
        self.run = run
    }

    /// Arguments of `/usr/bin/osascript`.
    public static func arguments(handle: String, text: String) -> [String] {
        ["-e", script, "--", handle, text]
    }

    public func send(handle: String, text: String) throws(MessagesSendError) {
        let result: (status: Int32, stderr: String)
        do {
            result = try run(Self.arguments(handle: handle, text: text))
        } catch let error as MessagesSendError {
            throw error
        } catch {
            throw .messagesFailed("launch_failed")
        }
        guard result.status != 0 else { return }
        throw Self.classify(stderr: result.stderr)
    }

    /// Maps osascript's stderr to an error without keeping any of its text.
    /// Only the parsed AppleScript error number counts: a handle or a text quoted in the
    /// message (`"a-1743@x.com"`) never decides.
    static func classify(stderr: String) -> MessagesSendError {
        guard let number = errorNumber(in: stderr) else { return .messagesFailed("osascript_error") }
        if number == automationDeniedNumber { return .automationDenied }
        return .messagesFailed("osascript_error \(number)")
    }

    /// `errAEEventNotPermitted`: the user denied (or has not allowed) Automation of Messages.
    static let automationDeniedNumber = -1743

    /// The `(-NNNN)` that ends osascript's error line (`... execution error: <text> (-1743)`),
    /// digits only. A parenthesis inside the quoted text is never read: the number must close
    /// the output.
    static func errorNumber(in stderr: String) -> Int? {
        let line = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasSuffix(")"), let open = line.lastIndex(of: "(") else { return nil }
        let inner = line[line.index(after: open)..<line.index(before: line.endIndex)]
        guard inner.count <= 8, inner.first == "-" || inner.first?.isNumber == true,
            let n = Int(inner)
        else { return nil }
        return n
    }

    /// Runs `/usr/bin/osascript` with `arguments`, stdin and stdout on /dev/null, and kills it
    /// after `timeoutSeconds`.
    public static let osascript: Runner = { arguments in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            throw MessagesSendError.messagesFailed("launch_failed")
        }
        // Read stderr while it runs so a full pipe never blocks it.
        let errData = LockedData()
        let reader = DispatchQueue.global(qos: .utility)
        let readDone = DispatchSemaphore(value: 0)
        reader.async {
            errData.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            readDone.signal()
        }
        if done.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
            _ = readDone.wait(timeout: .now() + 2)
            throw MessagesSendError.messagesFailed("timeout")
        }
        _ = readDone.wait(timeout: .now() + 2)
        let stderr = String(decoding: errData.get(), as: UTF8.self)
        return (process.terminationStatus, stderr)
    }
}

/// Bytes shared between the reader queue and the caller.
final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
