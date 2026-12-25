#if DEBUG
@testable import FondationKit
import Foundation
import Testing

/// The frame probe of the Mac is told of each write on the main thread, with its length (#26).
@MainActor @Suite(.serialized) struct DeviceStoreWriteProbeTests {
    @Test func aWriteOnTheMainThreadIsTimed() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("write-probe-\(UUID().uuidString)")
        let name = "probe-\(UUID().uuidString)"
        var told: [Double] = []
        DeviceStore.onWrite = { file, ms in if file == name { told.append(ms) } }
        defer { DeviceStore.onWrite = nil; try? FileManager.default.removeItem(at: folder) }
        #expect(DeviceStore(folder: folder, earlier: nil).write(name, ["words"]))
        #expect(told.count == 1)
        #expect(told.allSatisfy { $0 > 0 })
    }
}
#endif
