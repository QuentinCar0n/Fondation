import SwiftUI
import Testing
@testable import FondationKit

/// FStatus seen from the apps: tones, bot words and the label view.
@MainActor
struct FStatusViewsTests {
    @Test func fToneOfEachStatus() {
        #expect(FStatus.needsYou.fTone == .needsYou)
        #expect(FStatus.failed.fTone == .danger)
        #expect(FStatus.done.fTone == .success)
        #expect(FStatus.idle.fTone == .neutral)
        #expect(FStatus.allCases.filter { $0.fTone == .needsYou } == [.needsYou])
    }

    @Test func botStatusesUseTheSharedWords() {
        #expect(BotStatusWord.allCases.map(\.status) == [.needsYou, .working, .idle, .paused])
        #expect(FStatus(bot: .blocked, waiting: false, allStopped: false) == .needsYou)
        #expect(FStatus(bot: .idle, waiting: true, allStopped: false) == .needsYou)
        #expect(FStatus(bot: .working, waiting: false, allStopped: true) == .paused)
        #expect(FStatus(bot: .stopped, waiting: false, allStopped: false) == .paused)
        #expect(BotStatus.waitingApproval.fStatus == .needsYou)
        #expect(BotStatus.unknown("x").fStatus == nil)
    }

    @Test func labelRenders() throws {
        for status in FStatus.allCases {
            let r = ImageRenderer(content: FStatusLabel(status, mark: .symbol))
            let image = try #require(r.cgImage, "\(status)")
            #expect(image.width > 0)
        }
    }
}
