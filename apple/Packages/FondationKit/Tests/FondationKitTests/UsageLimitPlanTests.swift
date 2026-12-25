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
        XCTAssertEqual(p.title, "Usage limit")
        XCTAssertEqual(p.detail, "Resumes at 3:45 PM")
        XCTAssertEqual(p.primary, .continueWith(id: "Work", label: "Work"))
        XCTAssertEqual(p.primary?.title, "Use Work")
        XCTAssertEqual(p.menu, [.continueWith(id: "Home", label: "Home"), .retryNow, .cancelAutoResume, .snoozeUntilReset])
    }

    func testWithoutAccountTheMainButtonSetsTheResume() {
        let p = plan(reset: 600)
        XCTAssertEqual(p.detail, "Resets at 3:45 PM")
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
        XCTAssertEqual(p.title, "Usage limit over")
        XCTAssertNil(p.detail)
        XCTAssertEqual(p.primary, .resumeNow)
        XCTAssertTrue(p.menu.isEmpty)
    }

    func testAnUnknownResetOffersToResume() {
        let p = plan(reset: nil)
        XCTAssertEqual(p.title, "Usage limit")
        XCTAssertEqual(p.detail, "Reset time unknown")
        XCTAssertEqual(p.primary, .resumeNow)
    }

    func testTheNoticeSaysUntilWhen() {
        let reset = now.addingTimeInterval(60)
        XCTAssertEqual(UsageLimitPlan.notice(resetAt: reset, now: now), "Usage limit until \(TimestampFormat.current.time(reset))")
        let later = now.addingTimeInterval(3 * 86_400)
        XCTAssertTrue(UsageLimitPlan.notice(resetAt: later, now: now).hasSuffix(" at \(TimestampFormat.current.time(later))"))
        XCTAssertEqual(UsageLimitPlan.notice(resetAt: now.addingTimeInterval(-60), now: now), "Usage limit reached")
        XCTAssertEqual(UsageLimitPlan.notice(resetAt: nil, now: now), "Usage limit reached")
    }
}
