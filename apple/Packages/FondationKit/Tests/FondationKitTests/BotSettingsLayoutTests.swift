@testable import FondationKit
import XCTest

final class BotSettingsLayoutTests: XCTestCase {
    func testSectionsHoldEveryItemOnceInOrder() {
        let items = BotSettingsLayout.sections.flatMap(\.items)
        XCTAssertEqual(items, BotSettingsItem.allCases)
        XCTAssertEqual(BotSettingsLayout.sections.map(\.title),
                       ["What it can do", "When it speaks first", "Who it is", "Where it lives"])
    }

    func testLimitsAndDuration() {
        XCTAssertEqual(BotSettingsSummary.limits(BotLimitsDTO()), "30 min · 300 actions")
        XCTAssertEqual(BotSettingsSummary.limits(BotLimitsDTO(maxTurnSecs: 5400, maxActionsPerTurn: 1)), "1 h 30 min · 1 action")
        XCTAssertEqual(BotSettingsSummary.duration(45), "45 s")
        XCTAssertEqual(BotSettingsSummary.duration(3600), "1 h")
    }

    func testValuesThatLoad() {
        XCTAssertNil(BotSettingsSummary.schedules(nil))
        XCTAssertEqual(BotSettingsSummary.schedules(0), "None")
        XCTAssertEqual(BotSettingsSummary.schedules(2), "2")
        XCTAssertNil(BotSettingsSummary.team(nil))
        XCTAssertEqual(BotSettingsSummary.team(0), "Alone")
        XCTAssertEqual(BotSettingsSummary.team(1), "1 bot")
        XCTAssertEqual(BotSettingsSummary.team(3), "3 bots")
        XCTAssertNil(BotSettingsSummary.channels(nil))
        XCTAssertEqual(BotSettingsSummary.channels(BotChannelsDTO()), "Off")
    }

    func testPersonaAndWorkspace() {
        XCTAssertEqual(BotSettingsSummary.persona(""), "Default")
        XCTAssertEqual(BotSettingsSummary.persona("  Careful\nsecond line"), "Careful")
        XCTAssertEqual(BotSettingsSummary.persona(String(repeating: "a", count: 40)).count, 28)
        XCTAssertEqual(BotSettingsSummary.workspace(BotWorkspaceDTO(kind: "vm")), "Virtual Mac")
        XCTAssertEqual(BotSettingsSummary.workspace(BotWorkspaceDTO()), "This Mac")
    }

    func testPauseControl() {
        XCTAssertEqual(BotPauseControl.of(.idle), .pause)
        XCTAssertEqual(BotPauseControl.of(.working), .pause)
        XCTAssertEqual(BotPauseControl.of(.waitingApproval), .pause)
        XCTAssertEqual(BotPauseControl.of(.paused), .resume)
        XCTAssertEqual(BotPauseControl.of(.stopped), .resume)
        XCTAssertEqual(BotPauseControl.of(.blocked), .tryAgain)
        XCTAssertNil(BotPauseControl.of(.unknown("x")))
        XCTAssertTrue(BotPauseControl.pause.isEnabled(allStopped: true))
        XCTAssertFalse(BotPauseControl.resume.isEnabled(allStopped: true))
        XCTAssertTrue(BotPauseControl.tryAgain.isEnabled(allStopped: false))
    }
}
