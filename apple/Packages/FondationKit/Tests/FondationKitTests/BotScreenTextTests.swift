import Foundation
import Testing
@testable import FondationKit

/// Freshness chip and holder line of a bot's Screen surface (design review BOT-11).
struct BotScreenTextTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func freshCaptureIsLive() {
        #expect(BotScreenFreshness.of(capturedAt: now, paused: false, now: now) == .live)
        #expect(BotScreenFreshness.of(capturedAt: now.addingTimeInterval(-4.9), paused: false, now: now) == .live)
        // A clock a little ahead never reads as negative age.
        #expect(BotScreenFreshness.of(capturedAt: now.addingTimeInterval(3), paused: false, now: now) == .live)
    }

    @Test func olderCaptureSaysItsAge() {
        #expect(BotScreenFreshness.of(capturedAt: now.addingTimeInterval(-12), paused: false, now: now).label == "12 s ago")
        #expect(BotScreenFreshness.of(capturedAt: now.addingTimeInterval(-185), paused: false, now: now).label == "3 min ago")
        #expect(BotScreenFreshness.of(capturedAt: now.addingTimeInterval(-7200), paused: false, now: now).label == "2 h ago")
    }

    @Test func pausedWinsOverAge() {
        #expect(BotScreenFreshness.of(capturedAt: now, paused: true, now: now) == .paused)
        #expect(BotScreenFreshness.paused.label == "Paused")
    }

    @Test func holderLineNamesWhoDrives() {
        #expect(BotScreenHolderText.line(botName: "Ops", botId: "a", holderId: nil, holderName: nil) == "No bot is using the screen")
        #expect(BotScreenHolderText.line(botName: "Ops", botId: "a", holderId: "a", holderName: "Ops") == "Ops is using the screen")
        #expect(BotScreenHolderText.line(botName: "Ops", botId: "a", holderId: "b", holderName: "Scout") == "Waiting for the screen (Scout has it)")
        #expect(BotScreenHolderText.line(botName: "Ops", botId: "a", holderId: "b", holderName: nil) == "Waiting for the screen (another bot has it)")
    }
}
