import FondationKit
import XCTest
@testable import FondationMobile

/// Long help of a row goes to the page's info button (#14).
@MainActor
final class PageInfoRowsTests: XCTestCase {
    func testOnlyASentenceOfARowGoesBehindTheButton() {
        XCTAssertNil(MSRowHint.note(nil))
        XCTAssertNil(MSRowHint.note("Opens the list"))
        let sentence = "Removes the device from your account and signs it out of every Mac."
        XCTAssertEqual(MSRowHint.note(sentence), sentence)
    }

    func testAnOfflineMachineSaysItsStateAndKeepsTheHelpApart() throws {
        let json = #"{"id":"h1","name":"Studio","os":"macos","arch":"arm64","version":"1","noise_pub":"","sign_pub":"","online":false,"created_at":0}"#
        var host = try JSONDecoder().decode(AccountHostRecord.self, from: Data(json.utf8))
        XCTAssertEqual(MobileAccountPresentation.hostStatus(host, phase: nil), "Relay is offline")
        for phase in [nil, AccountRelayTunnel.Phase.idle] {
            XCTAssertTrue(try XCTUnwrap(MobileAccountPresentation.hostHelp(host, phase: phase)).contains("On Studio, check Settings"))
        }
        XCTAssertNil(MobileAccountPresentation.hostHelp(host, phase: .connecting))
        host.online = true
        XCTAssertNil(MobileAccountPresentation.hostHelp(host, phase: nil))
    }
}
