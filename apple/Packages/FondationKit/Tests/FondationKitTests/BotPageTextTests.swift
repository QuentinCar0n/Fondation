import Foundation
import Testing
@testable import FondationKit

/// The bot page's shared words: status line, app names (iPhone and Mac).
@MainActor
struct BotPageTextTests {
    static func bot(status: String) throws -> Bot {
        try BotModelsTests.decode(Bot.self, BotModelsTests.botJSON.replacingOccurrences(of: "\"waiting_approval\"", with: "\"\(status)\""))
    }

    @Test func statusLineNamesWhatTheBotDoes() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(BotStatusLine.text(bot: try Self.bot(status: "waiting_approval"), feed: nil, waiting: false, allStopped: false, now: now) == ("Needs you", true))
        #expect(BotStatusLine.text(bot: try Self.bot(status: "blocked"), feed: nil, waiting: false, allStopped: false, now: now) == ("Needs you", true))
        #expect(BotStatusLine.text(bot: try Self.bot(status: "working"), feed: nil, waiting: false, allStopped: false, now: now) == ("Working", false))
        #expect(BotStatusLine.text(bot: try Self.bot(status: "idle"), feed: nil, waiting: true, allStopped: false, now: now) == ("Needs you", true))
        #expect(BotStatusLine.text(bot: try Self.bot(status: "idle"), feed: nil, waiting: false, allStopped: true, now: now) == ("Stopped", false))
        #expect(BotStatusLine.text(bot: try Self.bot(status: "idle"), feed: nil, waiting: false, allStopped: false, now: now) == ("Sleeping", false))
    }

    @Test func statusLineCountsDownToTheNextCheck() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let idle = try Self.bot(status: "idle")
        let soon = BotTodayFeed(botId: idle.id, proactive: .init(enabled: true, nextCheckAt: 1_000_000_000 + 12 * 60_000))
        #expect(BotStatusLine.text(bot: idle, feed: soon, waiting: false, allStopped: false, now: now).text == "Next check in 12 min")
        let asleep = BotTodayFeed(botId: idle.id, proactive: .init(enabled: true, quietNow: true, nextCheckAt: 1_000_000_000))
        #expect(BotStatusLine.text(bot: idle, feed: asleep, waiting: false, allStopped: false, now: now).text.hasPrefix("Asleep until "))
    }

    @Test func appNamesReadPlainly() {
        #expect(BotAppName.displayName("com.apple.TextEdit") == "TextEdit")
        #expect(BotAppName.displayName("com.apple.iCal") == "Calendar")
        #expect(BotAppName.displayName("com.example.my-app") == "My app")
        #expect(BotAppName.bundleId(inAction: "Open com.apple.TextEdit") == "com.apple.TextEdit")
        #expect(BotAppName.bundleId(inAction: "Open Notes") == "com.apple.notes")
        #expect(BotAppName.bundleId(inAction: "Click the button") == nil)
    }
}
