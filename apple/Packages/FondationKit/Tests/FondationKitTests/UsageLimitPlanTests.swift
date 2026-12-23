import XCTest
@testable import FondationKit

final class UsageLimitPlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func account(_ id: String) throws -> ProviderAccount {
        try JSONDecoder().decode(ProviderAccount.self, from: Data(#"{"id":"\#(id)","provider":"claude","label":"\#(id)","instance_id":"i-\#(id)"}"#.utf8))
    }
    private func plan(reset: TimeInterval?, auto: Bool = false, snoozed: Date? = nil, accounts: [ProviderAccount] = []) -> UsageLimitPlan {
        UsageLimitPlan(resetAt: reset.map { now.addingTimeInterval($0) }, autoResume: auto, snoozedUntil: snoozed,
                       accounts: accounts, now: now, time: { _ in "at 3:45 PM" })
    }

    func testAnotherAccountComesFirstAndTheRestIsInTheMenu() throws {
        let p = try plan(reset: 600, auto: true, accounts: [account("Work"), account("Home")])
        XCTAssertEqual(p.message, "Usage limit reached. Resumes at 3:45 PM.")
        XCTAssertEqual(p.primary, .continueWith(id: "Work", label: "Work"))
        XCTAssertEqual(p.menu, [.continueWith(id: "Home", label: "Home"), .retryNow, .cancelAutoResume, .snoozeUntilReset])
    }

    func testWithoutAccountTheMainButtonSetsTheResume() {
        let p = plan(reset: 600)
        XCTAssertEqual(p.message, "Usage limit reached. Resets at 3:45 PM.")
        XCTAssertEqual(p.primary, .resumeAtReset)
        XCTAssertEqual(p.menu, [.retryNow, .snoozeUntilReset])
    }

    func testAlreadySetToResumeHasNoMainButton() {
        let p = plan(reset: 600, auto: true, snoozed: now.addingTimeInterval(600))
        XCTAssertNil(p.primary)
        XCTAssertEqual(p.menu, [.retryNow, .cancelAutoResume, .wakeNow])
    }

    func testAfterTheResetTheChatResumesNow() {
        let p = plan(reset: -60, auto: true)
        XCTAssertEqual(p.message, "The usage limit reset at 3:45 PM.")
        XCTAssertEqual(p.primary, .resumeNow)
        XCTAssertTrue(p.menu.isEmpty)
    }

    func testAnUnknownResetOffersToResume() {
        let p = plan(reset: nil)
        XCTAssertEqual(p.message, "Usage limit reached. Reset time unknown.")
        XCTAssertEqual(p.primary, .resumeNow)
    }
}
