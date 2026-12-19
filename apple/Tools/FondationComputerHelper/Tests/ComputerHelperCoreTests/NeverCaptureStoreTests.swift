import Foundation
import Testing

@testable import ComputerHelperCore

/// The last `never_capture` list survives a helper restart mid-turn.
struct NeverCaptureStoreTests {
    func tempPath() throws -> (URL, String) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("never-capture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("computer-helper-never-capture.json").path)
    }

    @Test func missingOrBadFileGivesDefaults() throws {
        let (dir, path) = try tempPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(NeverCaptureStore.load(path: path) == NeverCapture.defaults)
        try "not json".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(NeverCaptureStore.load(path: path) == NeverCapture.defaults)
    }

    @Test func savedListLoadsMergedWithDefaults() throws {
        let (dir, path) = try tempPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        try NeverCaptureStore.save(["com.example.Vault", "COM.APPLE.KEYCHAINACCESS"], path: path)
        let loaded = NeverCaptureStore.load(path: path)
        #expect(loaded == NeverCapture.defaults + ["com.example.Vault"])
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        // No temp file left beside it (atomic rename).
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["computer-helper-never-capture.json"])
    }

    @Test func explicitEmptyListMeansDefaultsOnly() throws {
        let (dir, path) = try tempPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        try NeverCaptureStore.save(["com.example.Vault"], path: path)
        try NeverCaptureStore.save([], path: path)
        #expect(NeverCaptureStore.load(path: path) == NeverCapture.defaults)
        try NeverCaptureStore.save(nil, path: path)
        #expect(NeverCaptureStore.load(path: path) == NeverCapture.defaults)
    }

    /// The state saves each list it receives and starts from the saved one.
    @Test func stateSavesAndRestoresTheList() async throws {
        let (dir, path) = try tempPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = HelperState(neverCapturePath: path)
        #expect(await first.neverCapture == NeverCapture.defaults)
        let (router, _, _) = makeRouter(state: first)
        _ = await router.handle(line: requestLine("never_capture", #"{"bundleIds":["com.example.Vault"]}"#))
        let restarted = HelperState(neverCapturePath: path)
        #expect(await restarted.neverCapture.contains("com.example.Vault"))
        #expect(NeverCapture.contains("com.1password.1password", in: await restarted.neverCapture))
    }
}

extension NeverCaptureStoreTests {
    @Test func storeLivesInTheMacDaemonDataDir() {
        #expect(
            HelperLaunch.neverCapturePath(applicationSupport: URL(fileURLWithPath: "/S"))
                == "/S/Fondation/computer-helper-never-capture.json")
    }
}
