import Foundation

/// One message for Mail.app to send, or to open as a draft (`local_mail_send`).
///
/// The daemon builds it (recipients, subject, quoted text of a reply) and only asks for a send
/// after the person allowed it on the chat's approval card. The helper checks the sizes again.
public struct MailOutgoing: Equatable, Sendable {
    public enum Mode: String, Sendable {
        /// Send at once (the daemon asked the person first).
        case send
        /// Open a compose window in Mail with everything filled in; nothing is sent.
        case draft
    }

    public var mode: Mode
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var body: String
    /// The account's address to send from; empty lets Mail choose.
    public var sender: String

    public init(
        mode: Mode, to: [String], cc: [String] = [], bcc: [String] = [], subject: String, body: String,
        sender: String = ""
    ) {
        self.mode = mode
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.sender = sender
    }

    public static let maxRecipients = 50
    public static let maxSubject = 998
    public static let maxBody = 100_000
    public static let maxAddress = 320

    /// A fixed word naming what is wrong, or nil. Never quotes a value.
    public func invalidReason() -> String? {
        let all = to + cc + bcc
        if to.isEmpty && mode == .send { return "no_recipient" }
        if all.count > Self.maxRecipients { return "too_many_recipients" }
        if !all.allSatisfy(Self.plausibleAddress) { return "bad_address" }
        if !sender.isEmpty && !Self.plausibleAddress(sender) { return "bad_sender" }
        if subject.count > Self.maxSubject || subject.contains(where: \.isNewline) { return "bad_subject" }
        if body.count > Self.maxBody { return "body_too_long" }
        return nil
    }

    /// One address, `name@host` (a display name is not accepted here: the daemon passes bare
    /// addresses). No spaces, no line breaks, one `@`, a dot in the host.
    public static func plausibleAddress(_ a: String) -> Bool {
        guard a.count <= maxAddress, !a.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" || $0 == "," }) else {
            return false
        }
        let parts = a.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."),
            !parts[1].hasSuffix(".")
        else { return false }
        return true
    }
}

public enum MailSendError: Error, Equatable, Sendable {
    /// The person has not allowed the helper to control Mail (AppleScript error -1743).
    case automationDenied
    /// The message breaks a limit (`MailOutgoing.invalidReason`).
    case invalid(String)
    /// Any other failure: fixed words (`osascript_error <number>`, `timeout`, `launch_failed`),
    /// never osascript's stderr, which can quote an address or the subject.
    case mailFailed(String)
}

/// Sends (or opens as a draft) one message through Mail.app with `osascript`.
///
/// Same rule as `MessagesSender`: the script is a constant and every value reaches it as
/// `argv` after `--`, so nothing the agent wrote can change the script.
public struct MailSender: Sendable {
    public static let script = """
        on run argv
            set theMode to item 1 of argv
            set theSender to item 2 of argv
            set theSubject to item 3 of argv
            set theBody to item 4 of argv
            set toList to paragraphs of (item 5 of argv)
            set ccList to paragraphs of (item 6 of argv)
            set bccList to paragraphs of (item 7 of argv)
            tell application "Mail"
                set isDraft to (theMode is "draft")
                set msg to make new outgoing message with properties {subject:theSubject, content:theBody, visible:isDraft}
                if theSender is not "" then set sender of msg to theSender
                tell msg
                    repeat with a in toList
                        if (a as text) is not "" then make new to recipient at end of to recipients with properties {address:(a as text)}
                    end repeat
                    repeat with a in ccList
                        if (a as text) is not "" then make new cc recipient at end of cc recipients with properties {address:(a as text)}
                    end repeat
                    repeat with a in bccList
                        if (a as text) is not "" then make new bcc recipient at end of bcc recipients with properties {address:(a as text)}
                    end repeat
                end tell
                if isDraft then
                    activate
                else
                    send msg
                end if
            end tell
        end run
        """

    /// Seconds before a hanging osascript is killed: under the daemon's 60 s wait, so a slow
    /// Mail launch comes back as `timeout` rather than as a dead helper.
    static let timeoutSeconds: Double = 45

    public typealias Runner = @Sendable ([String]) throws -> (status: Int32, stderr: String)

    private let run: Runner

    public init(run: @escaping Runner = MailSender.osascript) {
        self.run = run
    }

    /// Arguments of `/usr/bin/osascript`. Addresses are one per line.
    public static func arguments(_ m: MailOutgoing) -> [String] {
        [
            "-e", script, "--", m.mode.rawValue, m.sender, m.subject, m.body,
            m.to.joined(separator: "\n"), m.cc.joined(separator: "\n"), m.bcc.joined(separator: "\n"),
        ]
    }

    public func send(_ message: MailOutgoing) throws(MailSendError) {
        if let reason = message.invalidReason() { throw .invalid(reason) }
        let result: (status: Int32, stderr: String)
        do {
            result = try run(Self.arguments(message))
        } catch let error as MailSendError {
            throw error
        } catch {
            throw .mailFailed("launch_failed")
        }
        guard result.status != 0 else { return }
        throw Self.classify(stderr: result.stderr)
    }

    /// Only the AppleScript error number that closes stderr counts; its text is dropped.
    static func classify(stderr: String) -> MailSendError {
        guard let number = errorNumber(in: stderr) else { return .mailFailed("osascript_error") }
        if number == -1743 { return .automationDenied }
        return .mailFailed("osascript_error \(number)")
    }

    static func errorNumber(in stderr: String) -> Int? {
        let line = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasSuffix(")"), let open = line.lastIndex(of: "(") else { return nil }
        let inner = line[line.index(after: open)..<line.index(before: line.endIndex)]
        guard inner.count <= 8, inner.first == "-" || inner.first?.isNumber == true, let n = Int(inner) else {
            return nil
        }
        return n
    }

    /// Runs `/usr/bin/osascript`, stdin and stdout on /dev/null, killed after `timeoutSeconds`.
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
            throw MailSendError.mailFailed("launch_failed")
        }
        let errData = SendErrBuffer()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            errData.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            readDone.signal()
        }
        if done.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
            _ = readDone.wait(timeout: .now() + 2)
            throw MailSendError.mailFailed("timeout")
        }
        _ = readDone.wait(timeout: .now() + 2)
        return (process.terminationStatus, String(decoding: errData.get(), as: UTF8.self))
    }
}

/// Bytes shared between the reader queue and the caller.
final class SendErrBuffer: @unchecked Sendable {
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
