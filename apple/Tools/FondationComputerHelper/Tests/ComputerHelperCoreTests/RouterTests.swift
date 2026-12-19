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
            #expect(r.error == HelperErrorBody(code: .unauthorized, message: "bad token"))
        }
        // Missing token, and control requests too.
        let missing = try decodeResponse(await router.handle(line: requestLine("status", token: nil)))
        #expect(missing.error == HelperErrorBody(code: .unauthorized, message: "bad token"))
        let stop = try decodeResponse(await router.handle(line: requestLine("set_stopped", token: "x")))
        #expect(stop.error?.message == "bad token")
        // No expected token at all: everything is refused.
        let none = RequestRouter(backend: backend, state: HelperState(), token: { nil })
        let r = try decodeResponse(await none.handle(line: requestLine("ax_press")))
        #expect(r.error?.message == "bad token")
        #expect(backend.callNames.isEmpty)
        // An empty expected token never matches, even an empty request token.
        #expect(!TokenAuth.matches("", expected: ""))
        #expect(!TokenAuth.matches(nil, expected: ""))
        let empty = RequestRouter(backend: backend, state: HelperState(), token: { "" })
        let e = try decodeResponse(await empty.handle(line: requestLine("status", token: "")))
        #expect(e.error?.message == "bad token")
    }

    /// Stdio mode is its own auth case: only the empty or absent token `ProcessHelperClient`
    /// sends is accepted.
    @Test func stdioModeAcceptsOnlyEmptyToken() async throws {
        let router = RequestRouter(backend: FakeBackend(), state: HelperState(), auth: .stdioNoToken)
        #expect(try decodeResponse(await router.handle(line: requestLine("status", token: ""))).ok)
        #expect(try decodeResponse(await router.handle(line: requestLine("status", token: nil))).ok)
        let r = try decodeResponse(await router.handle(line: requestLine("status", token: testToken)))
        #expect(r.error?.message == "bad token")
    }

    /// m1 ruling: stop, then lock, then takeover, like `policy.rs`; the lock also wins over a
    /// never captured app.
    @Test func refusalPrecedence() async throws {
        let (router, backend, state) = makeRouter()
        await state.setStopped(true)
        await state.setScreenLocked(true)
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).error?.code == "stopped")
        #expect(try decodeResponse(await router.handle(line: requestLine("app_list"))).error?.code == "screen_locked")

        await state.setStopped(false)
        await state.setBanner(BannerState(botName: "Ada", phase: .running))
        await state.setScreenLocked(false)
        await state.observeUserEvent(userData: 0, at: Date())
        await state.setScreenLocked(true)
        #expect(await state.takeover.takenOver)
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).error?.code == "screen_locked")
        let never = requestLine("ax_tree", #"{"app":"com.bitwarden.desktop"}"#)
        #expect(try decodeResponse(await router.handle(line: never)).error?.code == "screen_locked")

        await state.setScreenLocked(false)
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).error?.code == "user_took_control")
        #expect(try decodeResponse(await router.handle(line: never)).error?.code == "not_found")
        #expect(backend.callNames.isEmpty)
    }

    /// I2: a paused banner keeps the mark and refuses actions; `running` clears it.
    @Test func pausedBannerKeepsTakeoverAndRefusesActions() async throws {
        let (router, _, state) = makeRouter()
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        await state.observeUserEvent(userData: 0, at: Date())
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"paused"}"#))
        #expect(await state.takeover.takenOver)
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).error?.code == "user_took_control")
        // Paused without a mark (user pause): actions still refused, reads served.
        await state.clearTakeover()
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).error?.code == "user_took_control")
        #expect(try decodeResponse(await router.handle(line: requestLine("app_list"))).ok)
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).ok)
    }

    /// I3: one banner per bot, keyed on `botId` (else `botName`). Another bot's `hidden` or
    /// `running` keeps the detection of a bot still running.
    @Test func twoBotsKeepTakeoverDetection() async throws {
        let (router, _, state) = makeRouter()
        func banner(_ id: String, _ phase: String) async {
            _ = await router.handle(line: requestLine("set_banner", #"{"botId":"\#(id)","botName":"Ada","state":"\#(phase)"}"#))
        }
        await banner("a", "running")
        await banner("b", "running")
        #expect(await state.banners.count == 2)
        await banner("b", "hidden")
        #expect(await state.turnActive)
        #expect(await state.observeUserEvent(userData: 0, at: Date()))
        // B starts again, A still runs: A's mark stays.
        await banner("b", "running")
        #expect(await state.takeover.takenOver)
        await banner("a", "hidden")
        #expect(await state.takeover.takenOver)
        // The last running bot ends: cleared.
        await banner("b", "hidden")
        #expect(await !state.takeover.takenOver)
        #expect(await state.banners.isEmpty)

        // Without botId the name is the key.
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Bob","state":"running"}"#))
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Bob","state":"hidden"}"#))
        #expect(await state.banners.keys.sorted() == ["Ada"])
    }

    /// R2-I1: a stop shortcut pressed while already stopped must not undo the next resume all.
    @Test func stopRequestWhileStoppedIsIgnored() async throws {
        let (router, _, state) = makeRouter()
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":true}"#))
        await state.requestStop()
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":false}"#))
        let st = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(st.result?["stopRequested"] == .bool(false))
    }

    /// R2-m1: Resume only counts while a banner is paused, and is dropped once none is.
    @Test func resumeRequestNeedsAPausedBanner() async throws {
        let (router, _, state) = makeRouter()
        await state.requestResume()
        #expect(await !state.resumeRequested)
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"paused","resumable":true}"#))
        await state.requestResume()
        #expect(await state.resumeRequested)
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"hidden"}"#))
        #expect(await !state.resumeRequested)
    }

    /// Card answered: `ack_user_events` clears the mark even with another bot running, keeps
    /// `lastUserEvent`, skips the backend and is accepted while stopped.
    @Test func ackUserEventsClearsTakeoverUnconditionally() async throws {
        let (router, backend, state) = makeRouter()
        #expect(HelperTools.control.contains("ack_user_events"))
        for id in ["a", "b"] {
            _ = await router.handle(line: requestLine("set_banner", #"{"botId":"\#(id)","botName":"Ada","state":"running"}"#))
        }
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        await state.observeUserEvent(userData: 0, at: t)
        #expect(await state.takeover.takenOver)
        let r = try decodeResponse(await router.handle(line: requestLine("ack_user_events")))
        #expect(r.ok && r.result == .emptyObject)
        #expect(await !state.takeover.takenOver)
        #expect(await state.takeover.lastUserEvent == t)
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).ok)

        await state.observeUserEvent(userData: 0, at: t + 1)
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":true}"#))
        await state.observeUserEvent(userData: 0, at: t + 2)
        let stopped = try decodeResponse(await router.handle(line: requestLine("ack_user_events", token: "x")))
        #expect(stopped.error?.message == "bad token")
        #expect(try decodeResponse(await router.handle(line: requestLine("ack_user_events"))).ok)
        #expect(backend.callNames == ["click"])
    }

    @Test func ensureCapturableRefusesNeverCapturedApps() throws {
        let ctx = ToolContext(neverCapture: NeverCapture.defaults) { nil }
        #expect(throws: HelperFailure.neverCaptured) { try ctx.ensureCapturable(bundleId: "com.apple.keychainaccess") }
        try ctx.ensureCapturable(bundleId: "com.apple.Notes")
    }

    @Test func checkInterruptedHonoursCancellation() async {
        let ctx = ToolContext(neverCapture: []) { nil }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await ctx.checkInterrupted()
                return nil as HelperFailure?
            } catch {
                return error as? HelperFailure
            }
        }
        #expect(await task.value == ToolContext.cancelled)
    }

    /// m2: the default `run(tool:args:context:)` checks once before the backend acts.
    @Test func defaultRunChecksBeforeForwarding() async {
        struct Plain: ToolBackend {
            func run(tool: String, args: JSONValue) async throws -> ToolOutput { ToolOutput() }
            func status() async -> HelperStatusDTO { HelperStatusDTO() }
            func inspect(tool: String, args: JSONValue) async -> InspectDTO { InspectDTO() }
        }
        let ctx = ToolContext(neverCapture: []) { .stopped }
        await #expect(throws: HelperFailure.stopped) { try await Plain().run(tool: "click", args: .emptyObject, context: ctx) }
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
        _ = await router.handle(line: requestLine("ack_user_events"))
        _ = await router.handle(line: requestLine("reset_banners"))
        #expect(backend.callNames.isEmpty)
        _ = await router.handle(line: requestLine("status"))
        _ = await router.handle(line: requestLine("inspect", #"{"tool":"click","args":{}}"#))
        #expect(backend.callNames == ["status", "inspect"])
    }

    @Test func bannerRequestsAreClearedByTheDaemonAnswer() async throws {
        let (router, _, state) = makeRouter()
        await state.setBanner(BannerState(botName: "Ada", phase: .paused, resumable: true))
        await state.requestResume()
        await state.requestStop()
        var st = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(st.result?["resumeRequested"] == .bool(true) && st.result?["stopRequested"] == .bool(true))
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":true}"#))
        st = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(st.result?["resumeRequested"] == .bool(false) && st.result?["stopRequested"] == .bool(false))
    }

    /// M3: any `set_stopped` answers a pending stop (the daemon read it before it sent either
    /// value), so a stale one never stops the next turn; a `paused` banner keeps a pending
    /// resume.
    @Test func setStoppedAnswersAPendingStopEitherWay() async throws {
        let (router, _, state) = makeRouter()
        await state.setBanner(BannerState(botName: "Ada", phase: .paused, resumable: true))
        await state.requestStop()
        await state.requestResume()
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":false}"#))
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Bob","state":"paused"}"#))
        let st = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(st.result?["stopRequested"] == .bool(false) && st.result?["resumeRequested"] == .bool(true))
    }

    /// M3: the banner's Stop refuses actions at once, before the daemon's next poll; reads
    /// are still served.
    @Test func pendingStopRefusesActions() async throws {
        let (router, backend, state) = makeRouter()
        _ = await router.handle(line: requestLine("set_banner", #"{"botName":"Ada","state":"running"}"#))
        await state.requestStop()
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).error?.code == "stopped")
        #expect(try decodeResponse(await router.handle(line: requestLine("app_list"))).ok)
        #expect(backend.callNames == ["app_list"])
        _ = await router.handle(line: requestLine("set_stopped", #"{"stopped":false}"#))
        #expect(try decodeResponse(await router.handle(line: requestLine("click"))).ok)
    }

    /// C1: `reset_banners` drops every banner, the takeover mark and the pending requests, so
    /// the daemon's resync starts from a clean helper. The idle time is kept.
    @Test func resetBannersClearsBannersMarkAndRequests() async throws {
        let (router, backend, state) = makeRouter()
        await state.setBanner(BannerState(botId: "a", botName: "Ada", phase: .running))
        await state.setBanner(BannerState(botId: "b", botName: "Bob", phase: .paused, resumable: true))
        let t = Date()
        await state.observeUserEvent(userData: 0, at: t)
        await state.requestResume()
        await state.requestStop()
        let r = try decodeResponse(await router.handle(line: requestLine("reset_banners")))
        #expect(r.ok)
        #expect(await state.banners.isEmpty)
        #expect(await !state.turnActive)
        #expect(await !state.takeover.takenOver)
        #expect(await state.takeover.lastUserEvent == t)
        let st = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(st.result?["resumeRequested"] == .bool(false) && st.result?["stopRequested"] == .bool(false))
        #expect(st.result?["takeover"] == .bool(false))
        #expect(backend.callNames == ["status"])
        // The daemon then sends its banner again: detection is back.
        _ = await router.handle(line: requestLine("set_banner", #"{"botId":"a","botName":"Ada","state":"running"}"#))
        #expect(await state.observeUserEvent(userData: 0, at: Date()))
    }

    /// C1: `status` carries the process's `bootId`, the same at every call; a new helper
    /// (a new state) has another.
    @Test func statusCarriesABootId() async throws {
        let (router, _, state) = makeRouter()
        let a = try decodeResponse(await router.handle(line: requestLine("status")))
        let b = try decodeResponse(await router.handle(line: requestLine("status")))
        #expect(a.result?["bootId"] == .string(state.bootId))
        #expect(b.result?["bootId"] == a.result?["bootId"])
        #expect(!state.bootId.isEmpty)
        #expect(HelperState().bootId != state.bootId)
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

    /// R2-I1: the turn generation moves on a turn start, a resume and an approval answer, and
    /// reaches the backend so it drops its cached capture content.
    @Test func turnGenerationCountsTurnStartsAndReachesBackend() async throws {
        let (router, backend, state) = makeRouter()
        #expect(await state.turnGeneration == 0)
        await state.setBanner(BannerState(botName: "Ada", phase: .running))
        #expect(await state.turnGeneration == 1)
        // Running again (no phase change) is not a new turn.
        await state.setBanner(BannerState(botName: "Ada", phase: .running))
        #expect(await state.turnGeneration == 1)
        _ = try decodeResponse(await router.handle(line: requestLine("app_list")))
        // Pause then resume, another bot, an approval answer: each counts.
        await state.setBanner(BannerState(botName: "Ada", phase: .paused))
        #expect(await state.turnGeneration == 1)
        await state.setBanner(BannerState(botName: "Ada", phase: .running))
        #expect(await state.turnGeneration == 2)
        await state.setBanner(BannerState(botName: "Bob", phase: .running))
        #expect(await state.turnGeneration == 3)
        await state.ackUserEvents()
        #expect(await state.turnGeneration == 4)
        // Hidden then running is a new turn too.
        await state.setBanner(BannerState(botName: "Ada", phase: .hidden))
        await state.setBanner(BannerState(botName: "Ada", phase: .running))
        #expect(await state.turnGeneration == 5)
        _ = try decodeResponse(await router.handle(line: requestLine("app_list")))
        #expect(backend.generations.withLock { $0 } == [1, 5])
    }
}
