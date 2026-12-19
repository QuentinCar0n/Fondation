import XCTest
@testable import FondationKit

final class DeviceWallTests: XCTestCase {
    private func dev(_ id: String, _ state: String = "Booted") -> DeviceInfo {
        let json = #"{"id":"\#(id)","name":"\#(id)","platform":"ios","runtime":"iOS 27.0","state":"\#(state)","is_available":true}"#
        return try! JSONDecoder().decode(DeviceInfo.self, from: Data(json.utf8))
    }

    func testWallShowsOnlyRunningDevicesInListOrder() {
        let list = [dev("a"), dev("b", "Shutdown"), dev("c")]
        XCTAssertEqual(DeviceWall.live(list).map(\.id), ["a", "c"])
    }

    func testJumpWrapsAroundBothWays() {
        let list = [dev("a"), dev("b"), dev("c")]
        XCTAssertEqual(DeviceWall.neighbor(of: "a", in: list, step: 1), "b")
        XCTAssertEqual(DeviceWall.neighbor(of: "c", in: list, step: 1), "a")
        XCTAssertEqual(DeviceWall.neighbor(of: "a", in: list, step: -1), "c")
        XCTAssertEqual(DeviceWall.neighbor(of: "zz", in: list, step: 1), "a")
        XCTAssertNil(DeviceWall.neighbor(of: "a", in: [], step: 1))
    }

    func testStatusLineKeepsTheLastBundleComponentAndRoundsFps() {
        XCTAssertEqual(DeviceWall.status(runtime: "iOS 27.0", foregroundApp: "com.ultra.Fondation", fps: 14.6),
                       "iOS 27.0 · Fondation · 15 fps")
        XCTAssertEqual(DeviceWall.status(runtime: "iOS 27.0", foregroundApp: nil, fps: 0), "iOS 27.0")
        XCTAssertEqual(DeviceWall.status(runtime: "Android", foregroundApp: "  ", fps: nil), "Android")
    }

    func testTilesAskForLessThanTheFocusedScreen() {
        for relay in [false, true] {
            let focus = DeviceVideoStream.params(relay: relay, profile: .focus)
            let tile = DeviceVideoStream.params(relay: relay, profile: .tile)
            let peek = DeviceVideoStream.params(relay: relay, profile: .peek)
            XCTAssertLessThan(tile.fps, focus.fps)
            XCTAssertLessThan(tile.bitrate, focus.bitrate)
            XCTAssertLessThanOrEqual(peek.fps, tile.fps)
            XCTAssertLessThanOrEqual(peek.scale, tile.scale)
            // The daemon clamps below these: never ask for less than it accepts.
            XCTAssertGreaterThanOrEqual(peek.fps, 5)
            XCTAssertGreaterThanOrEqual(peek.bitrate, 400_000)
            XCTAssertGreaterThanOrEqual(peek.scale, 0.25)
        }
        XCTAssertEqual(DeviceVideoStream.params(relay: false).fps, 60)
        XCTAssertEqual(DeviceVideoStream.params(relay: true).fps, 30)
    }

    func testRuntimeLabelDropsTheModelSuffix() {
        XCTAssertEqual(DeviceWall.runtimeLabel("iOS 27.2.iPhone19.4"), "iOS 27.2")
        XCTAssertEqual(DeviceWall.runtimeLabel("iOS 27.2.1"), "iOS 27.2.1")
        XCTAssertEqual(DeviceWall.runtimeLabel("Android"), "Android")
        XCTAssertEqual(DeviceWall.status(runtime: "iOS 27.2.iPhone19.4",
                                         foregroundApp: "com.callstack.agentdevice.runner.uitests.xctrunner", fps: 3),
                       "iOS 27.2 · xctrunner · 3 fps")
    }

    func testSingleDeviceGetsABiggerTile() {
        XCTAssertGreaterThan(DeviceWall.minimumTileWidth(count: 1), DeviceWall.minimumTileWidth(count: 4))
    }
}
