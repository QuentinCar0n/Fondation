@testable import FondationKit
import Foundation
import Testing

/// A half-written answer survives leaving the chat and a kill (#16).
@MainActor
struct AnswerDraftStoreTests {
    private let disk = DeviceStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent("answers-\(UUID().uuidString)"), earlier: nil)

    @Test func answersComeBackAfterAKillAndGoWithTheirQuestion() {
        let half = ["q1": PendingUserInputDraft(selectedOptionValues: ["a"]), "q2": PendingUserInputDraft(customAnswer: "half wri")]
        AnswerDraftStore(disk: disk).keep("req_1", half)
        let again = AnswerDraftStore(disk: disk)
        #expect(again.answers("req_1") == half)
        #expect(again.answers("req_2").isEmpty)
        again.drop("req_1")
        #expect(AnswerDraftStore(disk: disk).answers("req_1").isEmpty)
    }

    @Test func onlyTheLastQuestionsAreKept() {
        let store = AnswerDraftStore(disk: disk)
        for i in 0..<(AnswerDraftStore.limit + 5) { store.keep("req_\(i)", ["q": PendingUserInputDraft(customAnswer: "\(i)")]) }
        let kept = (0..<(AnswerDraftStore.limit + 5)).filter { !store.answers("req_\($0)").isEmpty }
        #expect(kept.count == AnswerDraftStore.limit)
    }
}
