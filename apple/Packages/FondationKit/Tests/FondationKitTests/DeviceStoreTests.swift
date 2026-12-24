@testable import FondationKit
import Foundation
import Testing

/// Drafts and outbox on the disk, whatever happens to the settings service (#16).
struct DeviceStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("unsent-\(UUID().uuidString)")
    private let earlier = UserDefaults(suiteName: "unsent-\(UUID().uuidString)")!

    @Test func aValueIsOnTheDiskWithoutTheSettingsService() {
        #expect(DeviceStore(folder: folder, earlier: nil).write("t", ["one"]))
        #expect(DeviceStore(folder: folder, earlier: nil).read("t", as: [String].self) == ["one"])
    }

    /// Text saved by the version before this one.
    @Test func anEarlierValueMovesToTheFileOnce() throws {
        earlier.set(try JSONEncoder().encode(["old"]), forKey: "t")
        let s = DeviceStore(folder: folder, earlier: earlier)
        #expect(s.read("t", as: [String].self) == ["old"])
        #expect(s.write("t", [String]()))
        #expect(earlier.object(forKey: "t") == nil)
        earlier.set(try JSONEncoder().encode(["old"]), forKey: "t") // the removal did not reach the disk
        #expect(s.read("t", as: [String].self) == [])
    }

    @Test func anUnreadableFileIsKeptAside() throws {
        let s = DeviceStore(folder: folder, earlier: nil)
        s.write("t", ["one"])
        try Data("{ cut".utf8).write(to: folder.appendingPathComponent("t.json"))
        #expect(s.read("t", as: [String].self) == nil)
        s.write("t", ["two"])
        #expect(try String(contentsOf: folder.appendingPathComponent("t.unreadable.json"), encoding: .utf8) == "{ cut")
    }

    @Test func aFailedWriteSaysSoAndKeepsTheEarlierValue() throws {
        earlier.set(try JSONEncoder().encode(["old"]), forKey: "t")
        try Data().write(to: folder) // a file where the folder should be
        #expect(!DeviceStore(folder: folder, earlier: earlier).write("t", ["new"]))
        #expect(earlier.object(forKey: "t") != nil)
    }
}
