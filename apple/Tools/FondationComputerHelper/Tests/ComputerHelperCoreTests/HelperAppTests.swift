import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import ComputerHelperCore

/// Pure parts of the helper app (Task 19): banner texts and rows, the banner window kept out
/// of captures, launch mode, file paths, request auth per transport, the stdio loop and the
/// login item decision. Nothing here shows a window, registers a login item or captures.
struct BannerTextTests {
    @Test func bannerTitleFormatting() {
        #expect(BannerText.title(botName: "Ops", state: .running) == "Ops is in control")
        #expect(BannerText.title(botName: "Ops", state: .paused) == "Ops is paused")
        #expect(BannerText.title(botName: "Ops", state: .hidden) == "")
        #expect(BannerText.button(.running) == "Stop")
        #expect(BannerText.button(.paused) == "Resume")
        #expect(BannerText.button(.hidden) == "")
    }

    @Test func bannerTitleCleansTheName() {
        #expect(BannerText.title(botName: " Ops\nnight\tshift ", state: .running) == "Ops night shift is in control")
        #expect(BannerText.title(botName: "  ", state: .paused) == "A bot is paused")
        let long = String(repeating: "x", count: 80)
        let title = BannerText.title(botName: long, state: .running)
        #expect(title == String(repeating: "x", count: BannerText.maxNameLength) + "\u{2026} is in control")
    }

    @Test func bannerRowsListEveryShownBot() {
        let banners: [String: BannerState] = [
            "bot_b": BannerState(botId: "bot_b", botName: "Beta", phase: .paused, resumable: true),
            "bot_a": BannerState(botId: "bot_a", botName: "Alpha", phase: .running),
        ]
        let rows = BannerModel.rows(
            banners: banners, stopped: false, stopRequested: false, resumeRequested: false)
        #expect(rows.map(\.key) == ["bot_a", "bot_b"])
        #expect(rows[0] == BannerRow(key: "bot_a", title: "Alpha is in control", button: "Stop", action: .stop, enabled: true))
        #expect(rows[1] == BannerRow(key: "bot_b", title: "Beta is paused", button: "Resume", action: .resume, enabled: true))
        #expect(BannerModel.rows(banners: [:], stopped: false, stopRequested: false, resumeRequested: false).isEmpty)
    }

    /// A pressed button stays disabled until the daemon answers (stop: `set_stopped`; resume:
    /// a `running` banner), so a second press cannot be mistaken for a new request.
    @Test func pressedButtonsWaitForTheDaemon() {
        let banners: [String: BannerState] = [
            "a": BannerState(botName: "A", phase: .running),
            "b": BannerState(botName: "B", phase: .paused, resumable: true),
        ]
        let asked = BannerModel.rows(
            banners: banners, stopped: false, stopRequested: true, resumeRequested: true)
        #expect(asked.map(\.enabled) == [false, false])
        let stopped = BannerModel.rows(
            banners: banners, stopped: true, stopRequested: false, resumeRequested: false)
        #expect(stopped[0].enabled == false)
        #expect(stopped[1].enabled == true)
    }

    @Test func bannerPresentsStateFromTheHelper() async {
        let state = HelperState()
        await state.setBanner(BannerState(botId: "bot_1", botName: "Ops", phase: .running))
        let rows = await BannerModel.rows(state: state)
        #expect(rows.map(\.title) == ["Ops is in control"])
        await state.setBanner(BannerState(botId: "bot_1", botName: "Ops", phase: .hidden))
        #expect(await BannerModel.rows(state: state).isEmpty)
    }

    /// The banner's buttons go through `HelperState`, which the daemon reads in `status`.
    @Test func bannerActionsReachTheState() async {
        let state = HelperState()
        await state.setBanner(BannerState(botId: "bot_1", botName: "Ops", phase: .running))
        await BannerModel.perform(.stop, on: state)
        #expect(await state.stopRequested)
        await state.setBanner(BannerState(botId: "bot_1", botName: "Ops", phase: .paused, resumable: true))
        await BannerModel.perform(.resume, on: state)
        #expect(await state.resumeRequested)
    }
}

struct OwnWindowsTests {
    @Test func registryCountsChanges() {
        let own = OwnWindows()
        #expect(own.ids.isEmpty)
        let g0 = own.generation
        own.insert(42)
        #expect(own.ids == [42])
        #expect(own.generation == g0 + 1)
        own.insert(42)
        #expect(own.generation == g0 + 1)
        own.remove(42)
        #expect(own.ids.isEmpty)
        #expect(own.generation == g0 + 2)
        own.remove(42)
        #expect(own.generation == g0 + 2)
    }

    /// The banner window is refused as a window target and its owner is left out of display
    /// captures, whatever pid the content reports for it.
    @Test func bannerWindowIsExcludedFromCaptures() {
        let own: Set<CGWindowID> = [42]
        #expect(ScreenCapture.isExcludedWindow(id: 42, ownerPid: 99, ownPid: 1, ownWindows: own))
        #expect(ScreenCapture.isExcludedWindow(id: 7, ownerPid: 1, ownPid: 1, ownWindows: own))
        #expect(!ScreenCapture.isExcludedWindow(id: 7, ownerPid: 99, ownPid: 1, ownWindows: own))
        let owners: [CGWindowID: pid_t] = [42: 99, 7: 50]
        #expect(ScreenCapture.ownerPids(of: own, windowOwners: owners) == [99])
        #expect(ScreenCapture.ownerPids(of: [], windowOwners: owners).isEmpty)
    }
}

struct HelperLaunchTests {
    @Test func launchModeFromArguments() {
        #expect(HelperLaunch.mode(arguments: ["/x/FondationComputerHelper"]) == .socket)
        #expect(HelperLaunch.mode(arguments: ["/x/FondationComputerHelper", "--stdio"]) == .stdio)
        // The program path itself never selects a mode.
        #expect(HelperLaunch.mode(arguments: ["--stdio"]) == .socket)
    }

    @Test func helperFilesLiveInTheMacDaemonDataDir() {
        let support = URL(fileURLWithPath: "/Users/u/Library/Application Support")
        #expect(HelperLaunch.socketPath(applicationSupport: support) == "/Users/u/Library/Application Support/Fondation/computer.sock")
        #expect(HelperLaunch.tokenPath(applicationSupport: support) == "/Users/u/Library/Application Support/Fondation/computer.token")
    }

    /// Socket: the token file is read again at each request, an empty file never
    /// authenticates. Stdio: only the empty token the process client sends.
    @Test func authPerTransport() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("helper-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("computer.token").path

        let socket = HelperLaunch.auth(for: .socket, tokenPath: path)
        #expect(!socket.accepts(""))
        #expect(!socket.accepts(nil))
        try "abc\n".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(socket.accepts("abc"))
        try "def".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(!socket.accepts("abc"))
        #expect(socket.accepts("def"))
        try "".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(!socket.accepts(""))
        #expect(!socket.accepts("def"))

        let stdio = HelperLaunch.auth(for: .stdio, tokenPath: path)
        #expect(stdio.accepts(""))
        #expect(stdio.accepts(nil))
        #expect(!stdio.accepts("def"))
    }

    @Test func stdioLoopAnswersEachLineInOrder() async throws {
        let router = RequestRouter(backend: FakeBackend(), state: HelperState(), auth: .stdioNoToken)
        let (lines, sink) = AsyncStream.makeStream(of: String.self)
        sink.yield(requestLine("status", token: "", id: "a"))
        sink.yield("   ")
        sink.yield(requestLine("status", token: "nope", id: "b"))
        sink.finish()
        let out = Replies()
        await HelperLaunch.serve(lines: lines, router: router) { out.append($0) }
        let replies = try out.all.map(decodeResponse)
        #expect(replies.map(\.id) == ["a", "b"])
        #expect(replies[0].ok)
        #expect(replies[1].error?.message == "bad token")
        #expect(out.all.allSatisfy { !$0.contains("\n") })
    }

    @Test func loginItemRegistersOnlyWhenAbsent() {
        #expect(LoginItemPlan.shouldRegister(.notRegistered))
        #expect(LoginItemPlan.shouldRegister(.notFound))
        #expect(!LoginItemPlan.shouldRegister(.enabled))
        // Waiting for the user's approval in System Settings: registering again would only
        // repeat the system notice.
        #expect(!LoginItemPlan.shouldRegister(.requiresApproval))
    }

    /// `status` names each missing permission; the app never asks for one at launch.
    @Test func missingPermissionsAreNamed() {
        let none = HelperStatusDTO(accessibility: false, screenRecording: false, inputMonitoring: false)
        #expect(HelperLaunch.missingPermissions(none) == ["accessibility", "screenRecording", "inputMonitoring"])
        let all = HelperStatusDTO(accessibility: true, screenRecording: true, inputMonitoring: true)
        #expect(HelperLaunch.missingPermissions(all).isEmpty)
    }
}

private final class Replies: Sendable {
    private let lines = Mutex<[String]>([])
    func append(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

/// Fix round 1, I2: bot input never reaches the banner, the banner never reaches the bot.
struct BannerGuardTests {
    /// (a) A press carried by an event the helper posted is ignored.
    @Test func bannerPressIgnoresMarkedEvents() {
        #expect(!BannerModel.shouldHandle(userData: EventMarker.value))
        #expect(BannerModel.shouldHandle(userData: 0))
        #expect(BannerModel.shouldHandle(userData: nil))
    }

    // Main display 1440x900 points, captured at 720x450: one image pixel is two points.
    let geometry = CaptureGeometry(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900), imageSize: CGSize(width: 720, height: 450))
    let banner = CGRect(x: 600, y: 24, width: 240, height: 40)

    /// (b) A point inside an own window is refused with the rectangle in capture pixels.
    @Test func pointOnBannerIsRefused() {
        let refusal = ReservedArea.refusal(
            at: CGPoint(x: 700, y: 40), reserved: [banner], geometry: geometry)
        #expect(refusal?.code == .invalidArgs)
        #expect(
            refusal?.message
                == "the point is on the Fondation banner (300,12,120,20); the banner is not part of the screen you control")
        #expect(ReservedArea.refusal(at: CGPoint(x: 700, y: 80), reserved: [banner], geometry: geometry) == nil)
        #expect(ReservedArea.refusal(at: CGPoint(x: 700, y: 40), reserved: [], geometry: geometry) == nil)
    }

    /// (b) The capture info lists the reserved rectangles that fall in the image, clipped.
    @Test func reservedRectsInCaptureInfo() {
        let offscreen = CGRect(x: 2000, y: 0, width: 100, height: 40)
        let edge = CGRect(x: 1400, y: 0, width: 100, height: 40)
        let rects = ReservedArea.imageRects(reserved: [banner, offscreen, edge], geometry: geometry)
        #expect(rects == [CGRect(x: 300, y: 12, width: 120, height: 20), CGRect(x: 700, y: 0, width: 20, height: 20)])
        #expect(
            ReservedArea.infoValue(rects)
                == .array([
                    .array([.int(300), .int(12), .int(120), .int(20)]),
                    .array([.int(700), .int(0), .int(20), .int(20)]),
                ]))
    }

    /// (c) The helper's own app is never an AX or focus target: `not_found`, like a capture
    /// of its window.
    @Test func helperOwnAppIsNeverTargeted() async throws {
        let (router, backend, _) = makeRouter()
        let own = "com.ultra.fondation.computer-helper"
        let cases: [(String, String)] = [
            ("ax_tree", #"{"app":"\#(own)"}"#),
            ("ax_tree", #"{"app":"COM.ULTRA.FONDATION.COMPUTER-HELPER"}"#),
            ("ax_press", #"{"elementId":"\#(own)|0.1"}"#),
            ("ax_set_value", #"{"elementId":"\#(own)|0","value":"x"}"#),
            ("window_focus", #"{"app":"\#(own)"}"#),
            ("screenshot", #"{"app":"\#(own)"}"#),
        ]
        for (tool, args) in cases {
            let reply = try decodeResponse(await router.handle(line: requestLine(tool, args)))
            #expect(reply.error?.code == "not_found", "\(tool) \(args)")
            #expect(reply.error?.message == HelperFailure.helperItself.message)
        }
        #expect(backend.callNames.isEmpty)
        let other = try decodeResponse(await router.handle(line: requestLine("ax_tree", #"{"app":"com.apple.TextEdit"}"#)))
        #expect(other.ok)
    }

    @Test func helperItselfByBundleOrPid() {
        #expect(SelfTarget.isHelper(bundleId: "com.ultra.fondation.computer-helper"))
        #expect(SelfTarget.isHelper(bundleId: "Com.Ultra.Fondation.Computer-Helper"))
        #expect(!SelfTarget.isHelper(bundleId: "com.ultra.fondation.mac"))
        #expect(!SelfTarget.isHelper(bundleId: nil))
        #expect(SelfTarget.isHelper(pid: 42, ownPid: 42))
        #expect(!SelfTarget.isHelper(pid: 43, ownPid: 42))
    }
}

/// Fix round 1 minors.
struct HelperLaunchMinorTests {
    /// m6: `--stdio` needs a real parent holding the pipes; launchd (pid 1) as parent means
    /// Launch Services started it, which gives the socket mode.
    @Test func stdioNeedsARealParent() {
        let args = ["/x/FondationComputerHelper", "--stdio"]
        #expect(HelperLaunch.mode(arguments: args, parentPid: 4242) == .stdio)
        #expect(HelperLaunch.mode(arguments: args, parentPid: 1) == .socket)
    }

    /// m5: a build under `.build/` never registers a login item.
    @Test func devBundlesSkipTheLoginItem() {
        #expect(LoginItemPlan.isDevBundle(path: "/r/apple/Tools/FondationComputerHelper/.build/FondationComputerHelper.app"))
        #expect(!LoginItemPlan.isDevBundle(path: "/Applications/Fondation.app/Contents/Helpers/FondationComputerHelper.app"))
    }

    /// m8: one helper per data dir; a second lock on the same file fails while the first is held.
    @Test func instanceLockIsExclusive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("helper-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("computer.lock").path
        let first = try #require(InstanceLock.acquire(path: path))
        #expect(InstanceLock.acquire(path: path) == nil)
        first.release()
        let again = InstanceLock.acquire(path: path)
        #expect(again != nil)
        again?.release()
        #expect(HelperLaunch.lockPath(applicationSupport: URL(fileURLWithPath: "/S")) == "/S/Fondation/computer.lock")
        #expect(HelperLaunch.daemonLockPath(applicationSupport: URL(fileURLWithPath: "/S")) == "/S/Fondation/daemon.lock")
    }

    /// m3: rows with the same keys are updated in place (a held press survives).
    @Test func sameKeysUpdateInPlace() {
        let a = BannerRow(key: "a", title: "A is in control", button: "Stop", action: .stop, enabled: true)
        var b = a
        b.enabled = false
        #expect(BannerModel.sameLayout([a], [b]))
        #expect(!BannerModel.sameLayout([a], [a, b]))
        var c = a
        c.key = "c"
        #expect(!BannerModel.sameLayout([a], [c]))
    }
}

/// Fix round 2, R2-I1: only takeover pauses (`resumable`) offer Resume, and a resume request
/// never outlives them.
struct ResumableBannerTests {
    /// Rule 1: `set_banner` stores `resumable` per banner; missing means false.
    @Test func setBannerStoresResumable() async throws {
        let (router, _, state) = makeRouter()
        _ = await router.handle(line: requestLine("set_banner", #"{"botId":"a","botName":"A","state":"paused","resumable":true}"#))
        _ = await router.handle(line: requestLine("set_banner", #"{"botId":"b","botName":"B","state":"paused"}"#))
        let banners = await state.banners
        #expect(banners["a"]?.resumable == true)
        #expect(banners["b"]?.resumable == false)
    }

    /// Rule 2: a user pause shows "<name> is paused" with no button.
    @Test func onlyResumablePausedRowsOfferResume() {
        let banners: [String: BannerState] = [
            "a": BannerState(botId: "a", botName: "A", phase: .paused, resumable: true),
            "b": BannerState(botId: "b", botName: "B", phase: .paused),
        ]
        let rows = BannerModel.rows(
            banners: banners, stopped: false, stopRequested: false, resumeRequested: false)
        #expect(rows[0] == BannerRow(key: "a", title: "A is paused", button: "Resume", action: .resume, enabled: true))
        #expect(rows[1] == BannerRow(key: "b", title: "B is paused", button: "", action: nil, enabled: false))
        // A row losing its button is a new layout (the view is rebuilt).
        var changed = rows
        changed[0] = BannerRow(key: "a", title: "A is paused", button: "", action: nil, enabled: false)
        #expect(!BannerModel.sameLayout(rows, changed))
    }

    /// Rule 3: Resume counts only while a paused banner is resumable.
    @Test func resumeRequestNeedsAResumablePause() async {
        let state = HelperState()
        await state.setBanner(BannerState(botId: "b", botName: "B", phase: .paused))
        await state.requestResume()
        #expect(await !state.resumeRequested)
        await state.setBanner(BannerState(botId: "a", botName: "A", phase: .paused, resumable: true))
        await state.requestResume()
        #expect(await state.resumeRequested)
    }

    /// Rule 4: the request is dropped as soon as no paused resumable banner remains, even
    /// while a user pause is still shown (the stale flag would resume a later takeover).
    @Test func resumeRequestDroppedWhenNoResumablePauseRemains() async {
        let state = HelperState()
        await state.setBanner(BannerState(botId: "b", botName: "B", phase: .paused))
        await state.setBanner(BannerState(botId: "a", botName: "A", phase: .paused, resumable: true))
        await state.requestResume()
        #expect(await state.resumeRequested)
        await state.setBanner(BannerState(botId: "a", botName: "A", phase: .hidden))
        #expect(await !state.resumeRequested)

        await state.setBanner(BannerState(botId: "a", botName: "A", phase: .paused, resumable: true))
        await state.requestResume()
        // The takeover pause became a user pause: nothing left to resume from the banner.
        await state.setBanner(BannerState(botId: "a", botName: "A", phase: .paused, resumable: false))
        #expect(await !state.resumeRequested)
    }
}
