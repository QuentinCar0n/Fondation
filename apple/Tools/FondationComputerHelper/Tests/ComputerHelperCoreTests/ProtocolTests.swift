import Foundation
import Testing

@testable import ComputerHelperCore

struct ProtocolTests {
    /// The three lines of the interfaces file, as checked on the Rust side by
    /// `protocol_matches_interface_lines` in `crates/fondation-bots/tests/helper_clients.rs`.
    static let interfaceLines = [
        #"{"id":"r1","token":"abc","tool":"ax_press","args":{"app":"com.apple.TextEdit","elementId":"e1"},"workspace":{"kind":"session"}}"#,
        #"{"id":"r1","ok":true,"result":{"a":1},"screenshotJpegB64":"AAAA","durationMs":42}"#,
        #"{"id":"r1","ok":false,"error":{"code":"screen_locked","message":"locked"}}"#,
    ]

    @Test func protocolMatchesDaemonShapes() throws {
        let lines = Self.interfaceLines
        let req = try JSONDecoder().decode(HelperRequest.self, from: Data(lines[0].utf8))
        #expect(req.id == "r1")
        #expect(req.token == "abc")
        #expect(req.tool == "ax_press")
        #expect(req.args["elementId"] == .string("e1"))
        #expect(req.workspace == .session)
        #expect(try jsonValue(try encodeLine(req)) == jsonValue(lines[0]))

        let ok = try decodeResponse(lines[1])
        #expect(ok.ok && ok.durationMs == 42 && ok.screenshotJpegB64 == "AAAA")
        #expect(try jsonValue(try encodeLine(ok)) == jsonValue(lines[1]))

        let err = try decodeResponse(lines[2])
        #expect(err.error == HelperErrorBody(code: .screenLocked, message: "locked"))
        #expect(try jsonValue(try encodeLine(err)) == jsonValue(lines[2]))
    }

    /// Exactly what `SocketHelperClient` writes for `inspect` (`control_request` in
    /// `client.rs`: uuid id, 64 hex token, `BotWorkspace::Session`), and a P4 vm workspace.
    @Test func decodesRustClientRequestLine() throws {
        let line = #"{"id":"6f1c2a9e-0d1b-4c43-9a57-2b8f3e1d7c40","token":"\#(testToken)","tool":"inspect","args":{"args":{"app":"com.apple.TextEdit","elementId":"com.apple.TextEdit|0.2"},"tool":"ax_press"},"workspace":{"kind":"session"}}"#
        let req = try JSONDecoder().decode(HelperRequest.self, from: Data(line.utf8))
        #expect(req.tool == HelperTools.inspect)
        #expect(req.token == testToken)
        #expect(req.args["tool"] == .string("ax_press"))
        #expect(req.args["args"]?["elementId"] == .string("com.apple.TextEdit|0.2"))

        let vm = #"{"id":"r2","token":"","tool":"status","args":{},"workspace":{"kind":"vm","vmId":"vm-1"}}"#
        let v = try JSONDecoder().decode(HelperRequest.self, from: Data(vm.utf8))
        #expect(v.workspace == .vm(vmId: "vm-1"))
        #expect(try jsonValue(try encodeLine(v)) == jsonValue(vm))
    }

    /// Replies carry only the keys `HelperResponse` (serde camelCase) reads; absent options are
    /// left out like `skip_serializing_if`, and `status` / `inspect` results use the keys of
    /// `HelperStatus` and `InspectResult`.
    @Test func encodesResponseRustParserAccepts() async throws {
        let (router, _, state) = makeRouter()
        await state.setNeverCapture(nil)
        let ok = try jsonValue(await router.handle(line: requestLine("click", #"{"x":1,"y":2}"#)))
        guard case .object(let o) = ok else { Issue.record("not an object"); return }
        #expect(Set(o.keys) == ["id", "ok", "result", "screenshotJpegB64", "durationMs"])
        #expect(o["id"] == .string("r1") && o["ok"] == .bool(true))
        if case .int(let ms) = o["durationMs"] { #expect(ms >= 0) } else { Issue.record("durationMs") }

        let err = try jsonValue(await router.handle(line: requestLine("click", "{}", token: "nope")))
        #expect(err == .object([
            "id": .string("r1"), "ok": .bool(false),
            "error": .object(["code": .string("unauthorized"), "message": .string("bad token")]),
        ]))

        let status = try jsonValue(await router.handle(line: requestLine("status")))
        guard case .object(let s) = status["result"] ?? .null else { Issue.record("status"); return }
        let rustStatusKeys: Set<String> = [
            "running", "accessibility", "screenRecording", "version", "screenLocked",
            "frontmostApp", "takeover", "lastUserEventMs", "stopped", "resumeRequested",
            "stopRequested",
            // Task 18 addition, read by the daemon for permission blocks.
            "inputMonitoring",
            // Helper process id: a change makes the daemon resync.
            "bootId",
        ]
        #expect(Set(s.keys).isSubset(of: rustStatusKeys))
        #expect(s["running"] == .bool(true))

        let inspect = try jsonValue(await router.handle(line: requestLine("inspect", #"{"tool":"ax_press","args":{"app":"com.apple.Notes"}}"#)))
        guard case .object(let i) = inspect["result"] ?? .null else { Issue.record("inspect"); return }
        let rustInspectKeys: Set<String> = [
            "frontmostApp", "elementApp", "elementRole", "elementFrame", "focusedRole", "screenSize",
        ]
        #expect(Set(i.keys).isSubset(of: rustInspectKeys))
        #expect(i["elementApp"] == .string("com.apple.Notes"))
    }

    /// m10: a `u64` above `Int64.max` stays exact; inspect arrays of the wrong length are
    /// left out instead of breaking Rust's `[f64; 4]` / `[f64; 2]`.
    @Test func representationGaps() throws {
        let big = #"{"n":18446744073709551615,"m":-3,"f":1.5}"#
        let v = try jsonValue(big)
        #expect(v["n"] == .uint(UInt64.max))
        #expect(v["m"] == .int(-3))
        #expect(v["f"] == .double(1.5))
        #expect(try jsonValue(try encodeLine(v)) == v)

        let bad = InspectDTO(elementRole: "AXButton", elementFrame: [1, 2, 3], screenSize: [1, 2, 3])
        #expect(try jsonValue(try encodeLine(bad)) == .object(["elementRole": .string("AXButton")]))
        let good = InspectDTO(elementFrame: [1, 2, 3, 4], screenSize: [1440, 900])
        #expect(try jsonValue(try encodeLine(good)) == .object([
            "elementFrame": .array([.int(1), .int(2), .int(3), .int(4)]),
            "screenSize": .array([.int(1440), .int(900)]),
        ]))
    }

    @Test func errorCodesMatchRust() {
        #expect(HelperErrorCode.allCases.map(\.rawValue).sorted() == [
            "helper_unavailable", "invalid_args", "not_found", "permission_missing",
            "screen_locked", "stopped", "target_changed", "unauthorized", "user_took_control",
        ])
    }

    /// `pointApps` keeps unknown owners as `null` (Rust `Vec<Option<String>>`), and a capture
    /// frame of the wrong length is left out like the other frames.
    @Test func inspectCarriesPointOwnersFocusAndCaptureFrame() throws {
        let dto = InspectDTO(
            frontmostApp: "com.apple.Safari", frontmostPid: 42, focusKnown: true,
            pointApps: ["com.apple.Safari", nil], captureFrame: [-1440, 0, 1440, 900])
        #expect(try jsonValue(try encodeLine(dto)) == .object([
            "frontmostApp": .string("com.apple.Safari"),
            "frontmostPid": .int(42),
            "focusKnown": .bool(true),
            "pointApps": .array([.string("com.apple.Safari"), .null]),
            "captureFrame": .array([.int(-1440), .int(0), .int(1440), .int(900)]),
        ]))
        let short = InspectDTO(captureFrame: [1, 2])
        #expect(try jsonValue(try encodeLine(short)) == .object([:]))
        let menu = InspectDTO(menuBar: true)
        #expect(try jsonValue(try encodeLine(menu)) == .object(["menuBar": .bool(true)]))
    }
}
