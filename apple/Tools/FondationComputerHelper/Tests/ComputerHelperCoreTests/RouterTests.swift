import Foundation
import Testing

@testable import ComputerHelperCore

struct RouterTests {
    static let readTools = ["screenshot", "ax_tree", "app_list"]
    static let actionTools = HelperTools.all.filter { !readTools.contains($0) }

    @Test func rejectsWrongToken() async throws {
        let (router, backend, _) = makeRouter()
        for token in ["nope", "", testToken + "0", String(testToken.dropLast())] {
            let r = try decodeResponse(await router.handle(line: requestLine("ax_press", token: token)))
            #expect(r.error == HelperErrorBody(code: .invalidArgs, message: "bad token"))
        }
        // Missing token, and control requests too.
        let missing = try decodeResponse(await router.handle(line: requestLine("status", token: nil)))
        #expect(missing.error == HelperErrorBody(code: .invalidArgs, message: "bad token"))
        let stop = try decodeResponse(await router.handle(line: requestLine("set_stopped", token: "x")))
        #expect(stop.error?.message == "bad token")
        // No expected token at all: everything is refused.
        let none = RequestRouter(backend: backend, state: HelperState(), token: { nil })
        let r = try decodeResponse(await none.handle(line: requestLine("ax_press")))
        #expect(r.error?.message == "bad token")
        #expect(backend.callNames.isEmpty)
        #expect(TokenAuth.matches("", expected: ""))
        #expect(!TokenAuth.matches(nil, expected: ""))
    }

    @Test func badLineKeepsItsId() async throws {
        let (router, _, _) = makeRouter()
        let r = try decodeResponse(await router.handle(line: #"{"id":"r9","tool":5}"#))
        #expect(r.id == "r9" && r.error?.code == "invalid_args")
        let u = try decodeResponse(await router.handle(line: requestLine("format_disk")))
        #expect(u.error == HelperErrorBody(code: .invalidArgs, message: "unknown tool"))
    }

    @Test func stoppedRefusesActionsButAllowsReads() async throws {
        let (router, backend, state) = makeRouter()
        let s = try decodeResponse(await router.handle(line: requestLine("set_stopped", #"{"stopped":true}"#)))
        #expect(s.ok && s.result == .object(["stopped": .bool(true)]))
        #expect(await state.stopped)
        for tool in Self.actionTools {
            let r = try decodeResponse(await router.handle(line: requestLine(tool)))
            #expect(r.error == HelperErrorBody(code: .stopped, message: "bots are stopped"), "\(tool)")
        }
        for tool in Self.readTools {
            let r = try decodeResponse(await router.handle(line: requestLine(tool)))
            #expect(r.ok, "\(tool)")
        }
        #expect(backend.callNames == Self.readTools)
        let status = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(status.result?["stopped"] == .bool(true))

        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":false}"#))
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).ok)
    }

    @Test func takeoverRefusesActionsWithUserTookControl() async throws {
        let (router, backend, state) = makeRouter()
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        #expect(await state.observeUserEvent(userData: 0, at: Date()))
        for tool in Self.actionTools {
            let r = try decodeResponse(await router.handle(line: requestLine(tool)))
            #expect(r.error == HelperErrorBody(code: .userTookControl, message: "user input detected"), "\(tool)")
        }
        for tool in Self.readTools {
            #expect(try decodeResponse(await router.handle(line: requestLine(tool))).ok, "\(tool)")
        }
        #expect(backend.callNames == Self.readTools)
        let status = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(status.result?["takeover"] == .bool(true))
        #expect(status.result?["lastUserEventMs"] != nil)
    }

    /// Takeover clearing on the wire: any `set_banner` (the daemon resumed, paused or ended
    /// the turn) and `set_stopped` drop the mark; `lastUserEventMs` stays for auto-resume.
    @Test func setBannerAndSetStoppedClearTakeover() async throws {
        let (router, _, state) = makeRouter()
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        await state.observeUserEvent(userData: 0, at: Date())
        #expect(await state.takeover.takenOver)
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        #expect(await !state.takeover.takenOver)
        #expect(await state.takeover.lastUserEvent != nil)
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).ok)

        await state.observeUserEvent(userData: 0, at: Date())
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":false}"#))
        #expect(await !state.takeover.takenOver)

        await state.clearTakeover()
        let bad = try decodeResponse(await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"blinking"}"#)))
        #expect(bad.error?.code == "invalid_args")
    }

    @Test func lockedRefusesEveryTool() async throws {
        let state = HelperState(screenLocked: true)
        let (router, backend, _) = makeRouter(state: state)
        #expect(HelperTools.all.count == 12)
        for tool in HelperTools.all {
            let r = try decodeResponse(await router.handle(line: requestLine(tool)))
            #expect(r.error == HelperErrorBody(code: .screenLocked, message: "screen is locked"), "\(tool)")
        }
        #expect(backend.callNames.isEmpty)
        let status = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(status.ok && status.result?["screenLocked"] == .bool(true))
    }

    @Test func neverCaptureAppIsNotReadable() async throws {
        let (router, backend, _) = makeRouter()
        for tool in ["ax_tree", "screenshot"] {
            for app in NeverCapture.defaults + ["COM.BITWARDEN.DESKTOP"] {
                let r = try decodeResponse(await router.handle(line: requestLine(tool, #"{"app":"\#(app)"}"#)))
                #expect(r.error?.code == "not_found", "\(tool) \(app)")
            }
        }
        #expect(backend.callNames.isEmpty)
        #expect(try decodeResponse(await router.handle(line: requestLine("ax_tree", #"{"app":"com.apple.Notes"}"#))).ok)
    }

    @Test func neverCaptureReplacesWholeList() async throws {
        let (router, _, state) = makeRouter()
        let r = try decodeResponse(await router.handle(line: requestLine("never_capture", #"{"bundleIds":["com.example.secret"]}"#)))
        #expect(r.ok)
        #expect(await state.neverCapture == ["com.example.secret"])
        // A default not in the new list is readable again.
        #expect(try decodeResponse(await router.handle(line: requestLine("ax_tree", #"{"app":"com.bitwarden.desktop"}"#))).ok)
        #expect(try decodeResponse(await router.handle(line: requestLine("screenshot", #"{"app":"com.example.secret"}"#))).error?.code == "not_found")
        // Empty list and absent list: defaults.
        _ = await router.handle(line: requestLine("never_capture", #"{"bundleIds":[]}"#))
        #expect(await state.neverCapture == NeverCapture.defaults)
        _ = await router.handle(line: requestLine("never_capture", #"{"bundleIds":["a.b"]}"#))
        _ = await router.handle(line: requestLine("never_capture", "{}"))
        #expect(await state.neverCapture == NeverCapture.defaults)
    }

    @Test func controlRequestsSkipBackendExceptStatusAndInspect() async throws {
        let (router, backend, _) = makeRouter()
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"paused"}"#))
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":false}"#))
        _ = await router.handle(line: requestLine("never_capture", #"{"bundleIds":[]}"#))
        #expect(backend.callNames.isEmpty)
        _ = await router.handle(line: requestLine("status"))
        _ = await router.handle(line: requestLine("inspect", #"{"tool":"click","args":{}}"#))
        #expect(backend.callNames == ["status", "inspect"])
    }

    @Test func bannerRequestsAreClearedByTheDaemonAnswer() async throws {
        let (router, _, state) = makeRouter()
        await state.requestResume()
        await state.requestStop()
        var st = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(st.result?["resumeRequested"] == .bool(true) && st.result?["stopRequested"] == .bool(true))
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":true}"#))
        st = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(st.result?["resumeRequested"] == .bool(false) && st.result?["stopRequested"] == .bool(false))
    }

    /// `set_stopped` during a long `type`: the backend checks between characters and the
    /// call ends with `stopped`; the next action is refused before reaching the backend.
    @Test func setStoppedInterruptsLongActionBetweenSteps() async throws {
        let backend = FakeBackend(holdAfter: 2)
        let (router, _, _) = makeRouter(backend)
        async let typing = router.handle(line: requestLine("type", #"{"text":"hello"}"#))
        for await _ in backend.reached { break }
        let s = try decodeResponse(await router.handle(line: requestLine("set_stopped", #"{"stopped":true}"#, id: "c1")))
        #expect(s.ok && s.id == "c1")
        backend.release()
        let r = try decodeResponse(await typing)
        #expect(r.error == HelperErrorBody(code: .stopped, message: "bots are stopped"))
        #expect(backend.typed.withLock { $0 } == "he")
        let next = try decodeResponse(await router.handle(line: requestLine("key", #"{"key":"return"}"#)))
        #expect(next.error?.code == "stopped")
        #expect(backend.callNames == ["type"])
    }

    @Test func longActionRunsToTheEndWithoutInterruption() async throws {
        let (router, backend, _) = makeRouter()
        let r = try decodeResponse(await router.handle(line: requestLine("type", #"{"text":"hello"}"#)))
        #expect(r.ok && r.result == .object(["typed": .int(5)]))
        #expect(backend.typed.withLock { $0 } == "hello")
    }
}
