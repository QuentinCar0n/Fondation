import XCTest
@testable import FondationMobile

final class SmokeTests: XCTestCase {
    func test_appModuleLoads() {
        XCTAssertEqual(MobileSurface.allCases.count, 7)
    }
}
