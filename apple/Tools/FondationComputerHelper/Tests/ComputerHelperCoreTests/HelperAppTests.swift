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
            "bot_b": BannerState(botId: "bot_b", botName: "Beta", phase: .paused),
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
            "b": BannerState(botName: "B", phase: .paused),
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
        await state.setBanner(BannerState(botId: "bot_1", botName: "Ops", phase: .paused))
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
