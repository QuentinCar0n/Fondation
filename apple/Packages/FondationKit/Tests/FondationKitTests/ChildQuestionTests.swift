@testable import FondationKit
import Testing

/// Which sub-agent questions are answered in the parent chat, and how (#12).
struct ChildQuestionTests {
    private func ask(_ more: [String: Any]) -> TurnItem {
        FondationTimelineStyleTests.item(["type": "user_input_request", "request_id": "q", "prompt": "Which branch?"].merging(more) { $1 })
    }

    @Test func thePlainQuestionOfAnAgentIsARow() {
        #expect(ChildQuestion.of(ask(["options": ["main", "dev"]])) == .row(question: nil))
        #expect(ChildQuestion.of(ask(["options": ["main"], "answer": "main"])) == nil)
        #expect(ChildQuestion.of(FondationTimelineStyleTests.item(["type": "secret_request", "request_id": "s"])) == nil)
    }

    /// Claude and Codex fill `questions` and leave `options` empty.
    @Test func oneSimpleChoiceOfARealAgentIsTheSameRow() throws {
        let item = ask(["options": [], "questions": [["id": "b", "question": "Which branch?", "options": [["label": "main"], ["label": "dev"]]]]])
        guard case .row(let question?) = ChildQuestion.of(item) else { Issue.record("not a row"); return }
        #expect(question.id == "b" && question.options.map(\.answerValue) == ["main", "dev"])
    }

    @Test func whatNeedsMoreThanOneTapIsAForm() {
        let one: [String: Any] = ["id": "a", "question": "A?", "options": [["label": "x"]]]
        func form(_ questions: [[String: Any]]) -> Bool {
            if case .form(let shown)? = ChildQuestion.of(ask(["questions": questions])) { return shown.count == questions.count }
            return false
        }
        #expect(form([one, one]))
        #expect(form([one.merging(["multi_select": true]) { $1 }]))
        #expect(form([["id": "a", "question": "A?", "options": [["label": "x", "description": "Faster, less safe"]]]]))
        if case .form(let shown)? = ChildQuestion.of(ask(["options": ["iOS", "Web"], "multi_select": true])) {
            #expect(shown.first?.multiSelect == true)
        } else { Issue.record("several choices need the form") }
    }
}
