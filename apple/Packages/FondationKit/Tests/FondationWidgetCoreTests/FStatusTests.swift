import Foundation
import Testing
@testable import FondationWidgetCore

/// One status vocabulary (design review CORE-2): words, symbols, tones and wire mappings.
@Suite struct FStatusTests {
    @Test func wordsAndSymbolsMatchTheDesignReview() {
        #expect(FStatus.allCases.map(\.label) == ["Needs you", "Working", "Sleeping", "Paused", "Failed", "Done", "Stopped"])
        #expect(FStatus.needsYou.symbol == "hand.raised.fill")
        #expect(FStatus.failed.symbol == "exclamationmark.triangle.fill")
        // Every status reads by shape too: one distinct symbol each.
        #expect(Set(FStatus.allCases.map(\.symbol)).count == FStatus.allCases.count)
    }

    @Test func amberIsForNeedsYouOnly() {
        #expect(FStatus.allCases.filter { $0.tone == .needsYou } == [.needsYou])
        #expect(FStatus.allCases.filter(\.isNeedsYou) == [.needsYou])
        #expect(FStatus.failed.tone == .danger && FStatus.stopped.tone == .danger)
        #expect(FStatus.done.tone == .success)
        #expect(FStatus.needsYouHexDark == 0xE0A030 && FStatus.needsYouHexLight == 0xB7791F)
    }

    @Test func botStatusesMap() {
        #expect(FStatus(botStatus: "waiting_approval") == .needsYou)
        #expect(FStatus(botStatus: "blocked") == .needsYou)
        #expect(FStatus(botStatus: "idle") == .idle)
        #expect(FStatus(botStatus: "working") == .working)
        #expect(FStatus(botStatus: "paused") == .paused)
        #expect(FStatus(botStatus: "stopped") == .stopped)
        #expect(FStatus(botStatus: "screen_busy") == nil)
    }

    @Test func turnPhasesMap() {
        for p in ["awaiting_input", "awaiting_approval", "waiting_for_approval", "waiting_for_input"] { #expect(FStatus(turnPhase: p) == .needsYou) }
        for p in ["completed", "idle", "settled"] { #expect(FStatus(turnPhase: p) == .done) }
        for p in ["failed", "error", "errored"] { #expect(FStatus(turnPhase: p) == .failed) }
        for p in ["starting", "running", "compacting", "something_new"] { #expect(FStatus(turnPhase: p) == .working) }
        #expect(FStatus(turnPhase: "cancelled") == .stopped)
        #expect(FStatus(turnPhase: "paused_usage_limit") == .paused)
    }

    @Test func liveActivityTextsUseTheVocabulary() {
        #expect(FondationTurnText.headline("starting") == "Working")
        #expect(FondationTurnText.headline("awaiting_input") == "Needs you")
        #expect(FondationTurnText.headline("completed") == "Done")
        #expect(FondationTurnText.symbol("awaiting_approval") == "hand.raised.fill")
        #expect(FondationBotText.symbol("waiting_approval") == "hand.raised.fill")
        #expect(FondationBotText.symbol("screen_busy") == FStatus.working.symbol)
    }
}
