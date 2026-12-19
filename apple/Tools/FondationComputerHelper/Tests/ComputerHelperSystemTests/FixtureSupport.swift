import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing

@testable import ComputerHelperCore

/// The gated tests post real events, read real accessibility trees and capture the screen.
/// They run only with `FONDATION_HELPER_AX_TESTS=1`, on a Mac where the test runner (Terminal
/// or the IDE) has Accessibility, Screen Recording and Input Monitoring, with nobody touching
/// the mouse or the keyboard during the run. Every test that posts an event first requires
/// the fixture to be the focused app (`requireFixtureFocused`) and posts nothing otherwise.
enum AXGate {
    static let enabled = ProcessInfo.processInfo.environment["FONDATION_HELPER_AX_TESTS"] == "1"
    static let reason: Comment =
        "needs FONDATION_HELPER_AX_TESTS=1 and Accessibility, Screen Recording and Input Monitoring granted"
}

/// Lines printed by the fixture app on stdout.
final class LineLog: Sendable {
    private let state = Mutex<(lines: [String], partial: String)>(([], ""))

    func append(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        state.withLock { s in
            s.partial += text
            while let nl = s.partial.firstIndex(of: "\n") {
                s.lines.append(String(s.partial[..<nl]))
                s.partial = String(s.partial[s.partial.index(after: nl)...])
            }
        }
    }

    var lines: [String] { state.withLock { $0.lines } }
}

/// The AppKit fixture (`TestFixture/main.swift`), wrapped in a temporary `.app` so it has a
/// bundle identifier, and started with its stdout piped to the test.
final class Fixture {
    static let bundleId = "com.ultra.fondation.computer-helper-fixture"
    static let secret = "fixture-secret-123"

    let process: Process
    let log: LineLog
    let appURL: URL

    var pid: pid_t { process.processIdentifier }

    private init(process: Process, log: LineLog, appURL: URL) {
        self.process = process
        self.log = log
        self.appURL = appURL
    }

    static func launch() async throws -> Fixture {
        let binary = try fixtureBinary()
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(
            "fch-fixture-" + UUID().uuidString.prefix(8))
        let app = dir.appendingPathComponent("ComputerHelperFixture.app")
        let macos = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        let exe = macos.appendingPathComponent("ComputerHelperFixture")
        try fm.copyItem(at: binary, to: exe)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleId,
            "CFBundleExecutable": "ComputerHelperFixture",
            "CFBundleName": "ComputerHelperFixture",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "NSPrincipalClass": "NSApplication",
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))

        let process = Process()
        process.executableURL = exe
        process.arguments = ["--secret", secret]
        let pipe = Pipe()
        process.standardOutput = pipe
        let log = LineLog()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { log.append(chunk) }
        }
        try process.run()
        let fixture = Fixture(process: process, log: log, appURL: app)
        guard await fixture.waitFor("ready", timeout: 15) else {
            fixture.stop()
            throw HelperFailure(.helperUnavailable, "fixture did not start")
        }
        return fixture
    }

    /// True once a line equal to `line` was printed.
    func waitFor(_ line: String, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if log.lines.contains(line) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return log.lines.contains(line)
    }

    func stop() {
        (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent())
    }

    /// `FONDATION_HELPER_FIXTURE`, else the product next to the test bundle, else
    /// `.build/debug` of the package.
    private static func fixtureBinary() throws -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FONDATION_HELPER_FIXTURE"] {
            return URL(fileURLWithPath: env)
        }
        var candidates: [URL] = []
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            candidates.append(
                bundle.bundleURL.deletingLastPathComponent()
                    .appendingPathComponent("ComputerHelperFixture"))
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(root.appendingPathComponent(".build/debug/ComputerHelperFixture"))
        guard let found = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw HelperFailure(.notFound, "ComputerHelperFixture not built")
        }
        return found
    }
}

/// Context that never interrupts, with the given never captured list.
func openContext(_ neverCapture: [String] = NeverCapture.defaults) -> ToolContext {
    ToolContext(neverCapture: neverCapture) { nil }
}

/// Nodes of `ax_tree` for the fixture.
func fixtureTree(_ backend: SystemBackend) async throws -> [PrunedNode] {
    let out = try await backend.run(
        tool: "ax_tree", args: .object(["app": .string(Fixture.bundleId)]),
        context: openContext())
    let nodes = out.result["nodes"] ?? .array([])
    let data = try JSONEncoder().encode(nodes)
    return try JSONDecoder().decode([PrunedNode].self, from: data)
}

/// Element ID of the fixture node carrying `identifier` (`AXIdentifier`).
func elementId(_ nodes: [PrunedNode], identifier: String) -> String? {
    nodes.first { ElementID.parse($0.id)?.identifier == identifier }?.id
}

/// Brings the fixture to the front through the `window_focus` tool, then requires it to
/// hold the keyboard focus (and, with `role`, the focused element to have that role). Fails
/// the test before anything is posted otherwise: events must never reach the user's apps.
func focusFixture(_ backend: SystemBackend, _ fixture: Fixture, role: String? = nil)
    async throws
{
    _ = try await backend.run(
        tool: "window_focus",
        args: .object(["app": .string(Fixture.bundleId), "title": .string("Fixture")]),
        context: openContext())
    try await requireFixtureFocused(fixture, role: role)
}

/// `#require`s, polling for up to 2 s, that the fixture is the app with the keyboard focus.
func requireFixtureFocused(_ fixture: Fixture, role: String? = nil) async throws {
    let pid = fixture.pid
    let focused = await eventually(timeout: 2) {
        let app = try? await AXQueue.quick { AccessibilityReader.focusedApplicationPid() }
        guard app == pid else { return false }
        guard let role else { return true }
        let current = try? await AXQueue.quick { AccessibilityReader.focusedRole() }
        return current == role
    }
    try #require(focused, "the fixture does not have the focus: nothing was posted")
}

/// Share of key-colour (#FF00FF, within JPEG tolerance) pixels of `capture` inside
/// `rect` (global screen points).
func keyColourShare(_ capture: Capture, in rect: CGRect) throws -> Double {
    let source = try #require(CGImageSourceCreateWithData(capture.jpeg as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let w = image.width
    let h = image.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drawn: Bool = pixels.withUnsafeMutableBytes { buf in
        guard
            let ctx = CGContext(
                data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    try #require(drawn)
    let g = capture.geometry
    let a = g.imagePoint(CGPoint(x: rect.minX, y: rect.minY))
    let b = g.imagePoint(CGPoint(x: rect.maxX, y: rect.maxY))
    let x0 = max(0, Int(a.x)), x1 = min(w, Int(b.x))
    let y0 = max(0, Int(a.y)), y1 = min(h, Int(b.y))
    guard x1 > x0, y1 > y0 else { return 0 }
    var hits = 0
    for y in y0..<y1 {
        for x in x0..<x1 {
            // Bitmap rows run top to bottom, like the image pixels of `CaptureGeometry`.
            let i = (y * w + x) * 4
            if pixels[i] > 200, pixels[i + 1] < 70, pixels[i + 2] > 200 { hits += 1 }
        }
    }
    return Double(hits) / Double((x1 - x0) * (y1 - y0))
}

/// Polls `condition` for up to `timeout` seconds.
func eventually(timeout: TimeInterval = 3, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
}

/// Collects the `eventSourceUserData` of the events an `InputTap` sees.
final class SeenEvents: Sendable {
    private let values = Mutex<[Int64]>([])
    func add(_ v: Int64) { values.withLock { $0.append(v) } }
    var all: [Int64] { values.withLock { $0 } }
}
