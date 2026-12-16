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
            == .error(code: "permission_missing", message: "full_disk_access"))
    }

    /// The wire shape of the interfaces file.
    @Test func pollReplyMatchesInterfaceShape() throws {
        let f = try FixtureDB()
        try f.insert(rowid: 1201, text: "Open TextEdit")
        let setCursor = try #require(requests(f).handle(tool: "imessage_poll", args: .object(["afterRowid": .null])))
        #expect(setCursor == .ok(.object(["maxRowid": .int(1201), "rows": .array([])])))
        let absent = try #require(requests(f).handle(tool: "imessage_poll", args: .emptyObject))
        #expect(absent == setCursor)

        let reply = try #require(requests(f).handle(
            tool: "imessage_poll", args: .object(["afterRowid": .int(1200), "limit": .int(200)])))
        guard case .ok(let value) = reply else {
            Issue.record("expected ok")
            return
        }
        #expect(value["maxRowid"] == .int(1201))
        let row = try #require(value["rows"]?.arrayValue?.first)
        #expect(row == .object([
            "rowid": .int(1201), "guid": .string("guid-1201"), "handle": .string("+33612345678"),
            "chatGuid": .string("iMessage;-;+33612345678"), "isGroup": .bool(false), "isFromMe": .bool(false),
            "service": .string("iMessage"), "text": .string("Open TextEdit"),
            "dateMs": .int(786_000_000_000 + 978_307_200_000),
        ]))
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

    /// Wired into the router: served while the global stop is on, never through the
    /// backend, and the twelve tools stay out of reach of the extra handler.
    @Test func routerServesIMessageOutsideTheStop() async throws {
        let f = try FixtureDB()
        try f.insert(rowid: 5)
        let rec = RecordingRunner()
        let state = HelperState()
        await state.setStopped(true)
        let router = RequestRouter(
            backend: NoBackend(), state: state, auth: .token({ "tok" }),
            extra: requests(f, rec).routerHandler)

        let poll = try decode(await router.handle(line:
            #"{"id":"r9","token":"tok","tool":"imessage_poll","args":{"afterRowid":null},"workspace":{"kind":"session"}}"#))
        #expect(poll.ok)
        #expect(poll.id == "r9")
        #expect(poll.result?["maxRowid"] == .int(5))
        #expect(poll.durationMs != nil)

        let send = try decode(await router.handle(line:
            #"{"id":"r10","token":"tok","tool":"imessage_send","args":{"handle":"+33612345678","text":"Saved."},"workspace":{"kind":"session"}}"#))
        #expect(send.ok)
        #expect(rec.calls.count == 1)

        // Wrong token: refused before the extra handler.
        let bad = try decode(await router.handle(line:
            #"{"id":"r11","token":"nope","tool":"imessage_send","args":{"handle":"+33612345678","text":"x"}}"#))
        #expect(bad.error?.code == "unauthorized")
        #expect(rec.calls.count == 1)

        // The stop still holds for the real tools.
        let click = try decode(await router.handle(line:
            #"{"id":"r12","token":"tok","tool":"click","args":{"x":1,"y":2}}"#))
        #expect(click.error?.code == "stopped")

        // Errors keep the protocol codes.
        let denied = RequestRouter(
            backend: NoBackend(), state: HelperState(), auth: .token({ "tok" }),
            extra: requests(f, RecordingRunner(status: 1, stderr: "(-1743)")).routerHandler)
        let r = try decode(await denied.handle(line:
            #"{"id":"r10","token":"tok","tool":"imessage_send","args":{"handle":"+33612345678","text":"Saved."}}"#))
        #expect(r.error == HelperErrorBody(code: .permissionMissing, message: "automation_messages"))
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
        for tool in HelperTools.all + Array(HelperTools.control) {
            #expect(await handler(tool, .emptyObject) == nil)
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
