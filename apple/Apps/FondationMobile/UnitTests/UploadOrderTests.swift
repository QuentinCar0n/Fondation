import FondationKit
import XCTest
@testable import FondationMobile

/// Images join the draft in the order they were picked, whichever upload ends first (issue #25).
@MainActor
final class UploadOrderTests: XCTestCase {
    private func ref(_ name: String) throws -> AssetRef {
        try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"\#(name)","filename":"\#(name)","mime":"image/png","size_bytes":1}"#.utf8))
    }

    func testAnUploadThatEndsFirstWaitsForTheOnesPickedBefore() throws {
        let q = MobileScreensUploadQueue()
        let a = q.add(filename: "a", mime: "image/png", data: Data()), b = q.add(filename: "b", mime: "image/png", data: Data())
        var draft: [String] = []
        q.finish(b, ref: try ref("b")) { draft.append($0.filename) }
        XCTAssertEqual(draft, [])
        XCTAssertEqual(q.items.count, 2)
        q.finish(a, ref: try ref("a")) { draft.append($0.filename) }
        XCTAssertEqual(draft, ["a", "b"])
        XCTAssertTrue(q.items.isEmpty)
    }

    func testAFailedOrRemovedUploadHoldsNobodyBack() throws {
        let q = MobileScreensUploadQueue()
        let ids = ["a", "b", "c", "d"].map { q.add(filename: $0, mime: "image/png", data: Data()) }
        var draft: [String] = []
        q.finish(ids[1], ref: try ref("b")) { draft.append($0.filename) }
        q.fail(ids[0], "no network")
        XCTAssertEqual(draft, ["b"])
        q.finish(ids[3], ref: try ref("d")) { draft.append($0.filename) }
        q.remove(ids[2])
        XCTAssertEqual(draft, ["b", "d"])
        XCTAssertEqual(q.items.map(\.filename), ["a"])
    }
}
