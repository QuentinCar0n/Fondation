import XCTest
@testable import FondationKit

/// Règles de réponse portées de T3 client-runtime/src/state/pendingUserInput.ts.
final class PendingUserInputTests: XCTestCase {
    private func q(_ id: String, multi: Bool, min: Int? = nil, custom: Bool? = nil, required: Bool? = nil) -> UserInputQuestionDTO {
        UserInputQuestionDTO(id: id, header: id.uppercased(), question: "\(id)?",
                             options: [.init(label: "iOS"), .init(label: "macOS"), .init(label: "Web", description: "Web")],
                             multiSelect: multi, minSelections: min, allowCustomAnswer: custom, required: required)
    }

    func testMultiSelectHonoursMinimumAndOrder() {
        let m = q("m", multi: true, min: 2, required: true)
        var d = PendingUserInput.toggle(m, nil, "macOS")
        XCTAssertNil(PendingUserInput.answer(m, d), "one of two required choices")
        d = PendingUserInput.toggle(m, d, "iOS")
        XCTAssertEqual(PendingUserInput.answer(m, d), .choices(["macOS", "iOS"]))
        d = PendingUserInput.toggle(m, d, "macOS")
        XCTAssertEqual(d.selectedOptionValues, ["iOS"])
        // Le texte libre ne remplace pas un minimum de cases requises.
        d = PendingUserInput.setCustom(m, d, "Android")
        XCTAssertNil(PendingUserInput.answer(m, d))
    }

    func testSingleChoiceAndCustomAnswer() {
        let s = q("s", multi: false)
        var d = PendingUserInput.toggle(s, nil, "iOS")
        d = PendingUserInput.toggle(s, d, "Web")
        XCTAssertEqual(PendingUserInput.answer(s, d), .text("Web"))
        XCTAssertTrue(PendingUserInput.isSelected(s, d, "Web"))
        d = PendingUserInput.setCustom(s, d, "  Watch  ")
        XCTAssertEqual(PendingUserInput.answer(s, d), .text("Watch"))
        XCTAssertFalse(PendingUserInput.isSelected(s, d, "Web"), "typing clears the radio")
        let closed = q("c", multi: false, custom: false)
        XCTAssertEqual(PendingUserInput.setCustom(closed, nil, "x"), PendingUserInputDraft())
        XCTAssertEqual(PendingUserInput.toggle(s, nil, "Unknown"), PendingUserInputDraft())
    }

    func testEmptyMultiAnswersNoneAndOptionalQuestionsAreSkipped() {
        let m = q("m", multi: true)
        XCTAssertEqual(PendingUserInput.answer(m, nil), .choices([]))
        XCTAssertEqual(UserInputAnswerDTO.choices([]).display, "None selected")
        let opt = q("o", multi: false, required: false)
        let s = q("s", multi: false)
        XCTAssertNil(PendingUserInput.answers([s, opt], [:]))
        let all = PendingUserInput.answers([s, opt], ["s": PendingUserInput.toggle(s, nil, "macOS")])
        XCTAssertEqual(all, ["s": .text("macOS")])
        XCTAssertEqual(UserInputOptionDTO(label: "Web", description: "Web").shownDescription, nil)
    }

    func testDecodesDaemonItemAndEncodesAnswers() throws {
        let json = """
        {"type":"user_input_request","request_id":"r","prompt":"p","options":[],"answer":null,"multi_select":false,
         "dismissible":true,"answers":{"platforms":["iOS","macOS"],"channel":"App Store"},
         "questions":[{"id":"platforms","header":"Plateformes","question":"Q?","options":[{"label":"iOS"},{"label":"macOS","description":"Mac"}],
                       "multi_select":true,"min_selections":2,"required":true}]}
        """
        let kind = try JSONDecoder().decode(TurnItemKindDTO.self, from: Data(json.utf8))
        XCTAssertEqual(kind.questions?.first?.minSelections, 2)
        XCTAssertEqual(kind.questions?.first?.options.last?.shownDescription, "Mac")
        XCTAssertEqual(kind.dismissible, true)
        XCTAssertEqual(kind.answers?["platforms"], .choices(["iOS", "macOS"]))
        XCTAssertEqual(kind.answers?["channel"]?.display, "App Store")
        let out = try JSONEncoder().encode(["a": UserInputAnswerDTO.choices(["x"]), "b": .text("y")])
        XCTAssertEqual(try JSONSerialization.jsonObject(with: out) as? NSDictionary, ["a": ["x"], "b": "y"])
    }
}
