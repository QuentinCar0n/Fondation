import Foundation
import Testing
@testable import FondationKit

/// The `<health_summary>` block of a chat started from Health: the bubble shows the question,
/// the block becomes a chip. The message itself (what the agent gets) is unchanged.
struct HealthSummaryAttachmentTests {
    private let question = "Look at my steps over the last 30 days. What stands out, and what should I keep an eye on?"
    private let header = "Health summary from Apple Health (iPhone), daily summaries computed on the phone, 2026-11-17 to 2026-12-16 (30 days). Read only; values are daily averages unless noted."
    private let steps = "- Steps (steps per day): average 20,069, low 23, high 34,780, previous period 13,980 (+43.6%), 30/30 days with data"

    @Test func theReportedMessageSplitsIntoQuestionAndSummary() {
        let msg = HealthModel.chatMessage(prompt: question, context: [header, steps].joined(separator: "\n"))
        let (summary, rest) = HealthSummaryAttachment.extract(msg)
        #expect(rest == question)
        let s = try! #require(summary)
        #expect(s.complete)
        #expect(s.days == 30)
        #expect(s.notes == [header])
        #expect(s.metrics.count == 1)
        #expect(s.metrics[0].name == "Steps")
        #expect(s.metrics[0].unit == "steps per day")
        #expect(s.metrics[0].facts == ["average 20,069", "low 23", "high 34,780", "previous period 13,980 (+43.6%)",
                                       "30/30 days with data"])
        #expect(s.title == "Health summary · Steps · 30 days")
        // The agent still gets the whole block: chatMessage is unchanged.
        #expect(msg.contains("<health_summary source=\"Fondation Health\""))
        #expect(msg.contains(steps))
        #expect(msg.hasSuffix("</health_summary>"))
    }

    @Test func severalMetrics() {
        let sleep = "- Sleep (min): average 412, low 300, high 520, 28/30 days with data, stages per night (min): deep 60, rem 90, core 250"
        let hr = "- Resting heart rate (bpm): average 54, low 50, high 60, 30/30 days with data"
        let msg = HealthModel.chatMessage(prompt: "Summarize my health", context: [header, steps, sleep].joined(separator: "\n"))
        let (s2, rest) = HealthSummaryAttachment.extract(msg)
        #expect(rest == "Summarize my health")
        #expect(s2?.metrics.map(\.name) == ["Steps", "Sleep"])
        #expect(s2?.title == "Health summary · Steps, Sleep · 30 days")
        // The stages keep their own list in one fact.
        #expect(s2?.metrics[1].facts.last == "stages per night (min): deep 60, rem 90, core 250")
        let (s3, _) = HealthSummaryAttachment.extract(
            HealthModel.chatMessage(prompt: "q", context: [header, steps, sleep, hr].joined(separator: "\n")))
        #expect(s3?.title == "Health summary · 3 metrics · 30 days")
    }

    @Test func aMissingClosingTagRunsToTheEnd() {
        let cut = "\(question)\n\n<health_summary source=\"Fondation Health\" note=\"x\">\n\(header)\n\(steps)"
        let (s, rest) = HealthSummaryAttachment.extract(cut)
        #expect(rest == question)
        #expect(s?.complete == false)
        #expect(s?.metrics.first?.name == "Steps")
    }

    @Test func messagesWithoutTheBlockAreUnchanged() {
        for text in ["", "hello", "What does <health_summary> mean?", "Line one\nnot <health_summary at line start"] {
            let (s, rest) = HealthSummaryAttachment.extract(text)
            #expect(s == nil)
            #expect(rest == text)
        }
    }

    @Test func textAfterTheBlockStays() {
        let msg = HealthModel.chatMessage(prompt: question, context: steps) + "\n\nAlso, be brief."
        let (s, rest) = HealthSummaryAttachment.extract(msg)
        #expect(s?.metrics.count == 1)
        #expect(s?.days == nil)
        #expect(s?.title == "Health summary · Steps")
        #expect(rest == question + "\n\nAlso, be brief.")
    }

    @Test func sampleDataAndNoDataSummaries() {
        let local = "Health summary from Apple Health (sample data), last 7 days. Daily summaries, read only."
        let (s, _) = HealthSummaryAttachment.extract(HealthModel.chatMessage(prompt: "q", context: local))
        #expect(s?.days == 7)
        #expect(s?.metrics.isEmpty == true)
        #expect(s?.title == "Health summary · 7 days")
        let (none, _) = HealthSummaryAttachment.extract(
            HealthModel.chatMessage(prompt: "q", context: header + "\nNo data synced yet."))
        #expect(none?.notes.last == "No data synced yet.")
    }
}
