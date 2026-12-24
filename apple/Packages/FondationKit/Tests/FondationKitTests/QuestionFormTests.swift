import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Testing
@testable import FondationKit

/// Questionnaire d'un agent (Claude `AskUserQuestion`, Codex `requestUserInput`) tel que le daemon
/// l'envoie : décodage, réponses envoyées, règles du bouton Submit, et captures des cartes Mac et
/// iPhone (seulement si FONDATION_RENDER_DIR est posé).
@MainActor
struct QuestionFormTests {
    /// Carte d'un `AskUserQuestion` telle que `claude_questions::card_kind` la sérialise.
    static let claudeItemJSON = #"""
    {"id":"itm_1","thread_id":"t1","run_id":"r1","ordinal":4,"created_at_ms":1,"updated_at_ms":1,
     "kind":{"type":"user_input_request","request_id":"ask_1","prompt":"2 questions: Auth · Platforms",
      "options":[],"answer":null,"multi_select":false,"dismissible":true,
      "questions":[
        {"id":"q1","header":"Auth","question":"Which sign-in method should the app use?","multi_select":false,
         "allow_custom_answer":true,"required":true,
         "options":[{"label":"Passkeys (Recommended)","description":"Face ID / Touch ID, no password"},
                    {"label":"Email link","description":"Magic link by email",
                     "preview":"Subject: Sign in to Fondation\n\n  Tap to sign in:\n  [ Sign in ]"}]},
        {"id":"q2","header":"Platforms","question":"Which platforms ship first?","multi_select":true,
         "allow_custom_answer":true,"required":true,
         "options":[{"label":"iOS","description":"iPhone and iPad"},{"label":"macOS","description":"Mac app"},
                    {"label":"Web","description":"Browser"}]}]}}
    """#

    static func item(answer: String? = nil, answers: String? = nil) throws -> TurnItem {
        var json = claudeItemJSON
        if let answer {
            let a = String(data: try JSONEncoder().encode(answer), encoding: .utf8)!
            json = json.replacingOccurrences(of: #""answer":null"#, with: #""answer":\#(a)"# + (answers.map { #","answers":\#($0)"# } ?? ""))
        }
        return try JSONDecoder().decode(TurnItem.self, from: Data(json.utf8))
    }

    /// A plain question of an agent: a prompt and options, no `questions`.
    static func plainItem() throws -> TurnItem {
        try JSONDecoder().decode(TurnItem.self, from: Data(#"""
        {"id":"itm_2","thread_id":"t1","run_id":"r1","ordinal":4,"created_at_ms":1,"updated_at_ms":1,
         "kind":{"type":"user_input_request","request_id":"ask_2","prompt":"Which **transport** should the daemon use?",
          "options":["QUIC 0-RTT (Recommended)","WebSocket, binary zstd","Plain HTTP/2"],"answer":null,"multi_select":false}}
        """#.utf8))
    }

    @Test func decodesEveryQuestionOptionAndPreview() throws {
        let item = try Self.item()
        let qs = try #require(item.kind.questions)
        #expect(qs.count == 2)
        #expect(qs[0].header == "Auth")
        #expect(qs[0].options[0].shownDescription == "Face ID / Touch ID, no password")
        #expect(qs[0].options[1].preview?.hasPrefix("Subject:") == true)
        #expect(qs[1].multiSelect)
        #expect(qs[1].allowsCustomAnswer)
        #expect(item.kind.dismissible == true)
    }

    @Test func answersEncodeAsTheDaemonExpects() throws {
        let qs = try #require(try Self.item().kind.questions)
        var drafts: [String: PendingUserInputDraft] = [:]
        // Nothing answered yet: Submit stays disabled.
        #expect(PendingUserInput.answers(qs, drafts) == nil)
        drafts["q1"] = PendingUserInput.toggle(qs[0], nil, "Passkeys (Recommended)")
        // A required multiple choice with nothing checked is not an answer.
        #expect(PendingUserInput.answers(qs, drafts) == nil)
        drafts["q2"] = PendingUserInput.toggle(qs[1], drafts["q2"], "macOS")
        drafts["q2"] = PendingUserInput.toggle(qs[1], drafts["q2"], "iOS")
        let answers = try #require(PendingUserInput.answers(qs, drafts))
        // Body of `respond_user_input.answers` (FondationStoreViewModel.respondUserInput).
        let body = try JSONSerialization.data(withJSONObject: answers.mapValues(\.jsonValue), options: .sortedKeys)
        #expect(String(data: body, encoding: .utf8) == #"{"q1":"Passkeys (Recommended)","q2":["macOS","iOS"]}"#)

        // "Other": the free text replaces the radio choice.
        drafts["q1"] = PendingUserInput.setCustom(qs[0], drafts["q1"], "  Sign in with Apple ")
        #expect(PendingUserInput.answers(qs, drafts)?["q1"] == .text("Sign in with Apple"))
        #expect(!PendingUserInput.isSelected(qs[0], drafts["q1"], "Passkeys (Recommended)"))
    }

    /// One question at a time, in order: Next waits for the answer, the last question submits.
    @Test func goesOneQuestionAtATime() throws {
        let qs = try #require(try Self.item().kind.questions)
        var drafts: [String: PendingUserInputDraft] = [:]
        #expect(QuestionFormStep.after(0, qs, drafts) == .wait)
        drafts["q1"] = PendingUserInput.toggle(qs[0], nil, "Passkeys (Recommended)")
        #expect(QuestionFormStep.after(0, qs, drafts) == .show(1))
        #expect(QuestionFormStep.after(1, qs, drafts) == .wait)
        drafts["q2"] = PendingUserInput.toggle(qs[1], nil, "iOS")
        #expect(QuestionFormStep.after(1, qs, drafts) == .submit)
        // Back on the first question: Next goes through the following ones again.
        #expect(QuestionFormStep.after(0, qs, drafts) == .show(1))
        // The Mac arrow keys skipped the first question: it comes back before Submit.
        drafts["q1"] = nil
        #expect(QuestionFormStep.after(1, qs, drafts) == .show(0))
        #expect(QuestionFormStep.after(5, qs, drafts) == .wait)
    }

    @Test func anOptionalQuestionIsShownButNotRequired() {
        let qs = [UserInputQuestionDTO(id: "a", question: "A?", options: [.init(label: "x")], required: true),
                  UserInputQuestionDTO(id: "b", question: "B?", options: [.init(label: "y")], required: false)]
        let drafts = ["a": PendingUserInput.toggle(qs[0], nil, "x")]
        #expect(QuestionFormStep.after(0, qs, drafts) == .show(1))
        #expect(QuestionFormStep.after(1, qs, drafts) == .submit)
    }

    @Test func aSingleChoiceMovesOnByItself() throws {
        let qs = try #require(try Self.item().kind.questions)
        #expect(QuestionFormStep.movesOnPick(0, qs, qs[0].options[0]))
        // An option with a preview stays, so the preview can be read.
        #expect(!QuestionFormStep.movesOnPick(0, qs, qs[0].options[1]))
        // Several choices, or the last question: the person decides.
        #expect(!QuestionFormStep.movesOnPick(1, qs, qs[1].options[0]))
        let last = [qs[1], qs[0]]
        #expect(!QuestionFormStep.movesOnPick(1, last, qs[0].options[0]))
    }

    @Test func labelsFollowTheStep() {
        #expect(QuestionStepTitle.text(count: 3, index: 1) == "Question 2 of 3")
        #expect(QuestionStepTitle.text(count: 1, index: 0) == "Question")
        #expect(QuestionFormCard.mainLabel(.wait, index: 0, count: 2) == "Next")
        #expect(QuestionFormCard.mainLabel(.show(1), index: 0, count: 2) == "Next")
        #expect(QuestionFormCard.mainLabel(.wait, index: 1, count: 2) == "Submit answers")
        #expect(QuestionFormCard.mainLabel(.show(0), index: 1, count: 2) == "Next")
        #expect(QuestionFormCard.mainLabel(.submit, index: 0, count: 1) == "Submit answer")
    }

    /// A question without `questions` uses the same card and still sends one text.
    @Test func aPlainQuestionSendsOneText() {
        let options = ["iOS", "macOS", "Web"]
        let one = PendingUserInput.plainQuestion(prompt: "Where?", options: options, multiSelect: false)
        #expect(PendingUserInput.answers([one], [:]) == nil)
        func sent(_ q: UserInputQuestionDTO, _ d: PendingUserInputDraft?) -> String? {
            PendingUserInput.answers([q], d.map { [q.id: $0] } ?? [:]).flatMap { PendingUserInput.plainAnswer($0, options: options) }
        }
        #expect(sent(one, PendingUserInput.toggle(one, nil, "Web")) == "Web")
        #expect(sent(one, PendingUserInput.setCustom(one, nil, " On paper ")) == "On paper")
        // Several choices: joined in the order they are offered, whatever the order of the taps.
        let many = PendingUserInput.plainQuestion(prompt: "Where?", options: options, multiSelect: true)
        let taps = PendingUserInput.toggle(many, PendingUserInput.toggle(many, nil, "Web"), "iOS")
        #expect(sent(many, taps) == "iOS, Web")
        #expect(sent(many, nil) == nil)
    }

    @MainActor @Test func theLabelOfAnAnsweredQuestionIsNeverCutAtLargeText() throws {
        #expect(QuestionFormSummary.labelAbove(.accessibility1, layout: .phone) && QuestionFormSummary.labelAbove(.accessibility5, layout: .phone))
        #expect(!QuestionFormSummary.labelAbove(.xxxLarge, layout: .phone) && !QuestionFormSummary.labelAbove(.accessibility5, layout: .mac))
        func height(_ text: String, wraps: Bool) throws -> Int {
            let renderer = ImageRenderer(content: QuestionHeaderChip(text: text, phone: true, wraps: wraps))
            renderer.proposedSize = ProposedViewSize(width: 80, height: nil)
            return try #require(renderer.cgImage).height
        }
        #expect(try height("Password manager", wraps: true) > height("Password", wraps: true))
    }

    @Test func summaryNamesTheOutcome() throws {
        #expect(QuestionFormSummary.outcome(nil, answers: nil) == nil)
        #expect(QuestionFormSummary.outcome(questionFormDismissedAnswer, answers: [:]) == "Skipped")
        #expect(QuestionFormSummary.outcome(questionFormClosedAnswer, answers: [:]) == "Closed without an answer")
        #expect(QuestionFormSummary.outcome("x", answers: ["q1": .text("x")]) == nil)
        let answered = try Self.item(answer: "Which sign-in…", answers: #"{"q1":"Email link","q2":["iOS","macOS"]}"#)
        #expect(answered.kind.answers?["q2"]?.display == "iOS, macOS")
    }

    // MARK: Captures

    @Test func renderQuestionnaireCards() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        let open = try Self.item()
        let qs = try #require(open.kind.questions)
        var drafts: [String: PendingUserInputDraft] = [:]
        drafts["q1"] = PendingUserInput.toggle(qs[0], nil, "Email link")
        drafts["q2"] = PendingUserInput.toggle(qs[1], nil, "iOS")
        drafts["q2"] = PendingUserInput.toggle(qs[1], drafts["q2"], "macOS")
        let half: [String: PendingUserInputDraft] = ["q1": PendingUserInput.toggle(qs[0], nil, "Passkeys (Recommended)")]
        let answered = try Self.item(answer: "Which sign-in method should the app use?\nEmail link\n\nWhich platforms ship first?\niOS, macOS",
                                     answers: #"{"q1":"Email link","q2":["iOS","macOS"]}"#)
        let skipped = try Self.item(answer: questionFormDismissedAnswer, answers: nil)

        let saved = FondationThemeStore.shared.theme
        defer { FondationThemeStore.shared.theme = saved }
        FondationThemeStore.shared.theme = .claude
        for dark in [true, false] {
            let scheme: ColorScheme = dark ? .dark : .light
            let suffix = dark ? "dark" : "light"
            func card(_ d: [String: PendingUserInputDraft], active: Int, layout: QuestionFormLayout) -> some View {
                QuestionFormCard(questions: qs, drafts: .constant(d), active: .constant(active), layout: layout,
                                 onSubmit: { _ in }, onDismiss: {})
            }
            // Mac: the drawer above the composer (header row of the drawer drawn for context).
            let mac = VStack(alignment: .leading, spacing: 0) {
                HStack {
                    QuestionStepTitle(count: 2, index: 1, layout: .mac)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 11)).foregroundStyle(FStyle.fgMuted(scheme))
                    Image(systemName: "xmark").font(.system(size: 11)).foregroundStyle(FStyle.fgMuted(scheme)).padding(.leading, 12)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                card(drafts, active: 1, layout: .mac).padding(.leading, 24).padding(.trailing, 16).padding(.bottom, 12)
            }
            .background(RoundedRectangle(cornerRadius: 16).fill(FStyle.composerBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(FStyle.composerBorder(scheme)))
            #if os(macOS)
            try save(mac, width: 720, scheme: scheme, dir: dir, name: "mac-card-\(suffix)")
            try save(card(half, active: 0, layout: .mac), width: 720, scheme: scheme, dir: dir, name: "mac-card-partial-\(suffix)")
            try save(QuestionFormSummary(item: answered, layout: .mac), width: 720, scheme: scheme, dir: dir, name: "mac-summary-\(suffix)")
            try save(QuestionFormSummary(item: skipped, layout: .mac), width: 720, scheme: scheme, dir: dir, name: "mac-summary-skipped-\(suffix)")
            #else
            // iPhone (run in the iOS Simulator: real iOS controls and Liquid Glass buttons).
            try save(MobileUserInputFormCard(item: open), width: 393, scheme: scheme, dir: dir, name: "ios-card-empty-\(suffix)")
            let phone = VStack(alignment: .leading, spacing: 12) {
                QuestionStepTitle(count: 2, index: 1, layout: .phone)
                card(drafts, active: 1, layout: .phone)
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(FStyle.cardBg(scheme)))
            try save(phone, width: 393, scheme: scheme, dir: dir, name: "ios-card-\(suffix)")
            let plain = try Self.plainItem()
            try save(MobileUserInputCard(item: plain, callbacks: TurnItemCallbacks()), width: 393, scheme: scheme, dir: dir, name: "ios-plain-\(suffix)")
            try save(MobileUserInputFormCard(item: answered), width: 393, scheme: scheme, dir: dir, name: "ios-summary-\(suffix)")
            #endif
        }
    }

    #if os(macOS)
    /// Captures through a real `NSHostingView` in an offscreen window, so text fields, buttons and
    /// scroll views draw as in the app (ImageRenderer leaves AppKit controls blank).
    private func save<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme, dir: String, name: String) throws {
        let framed = view
            .padding(16)
            .frame(width: width)
            .background(FStyle.canvas(scheme))
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: framed)
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        // @2x, like a Retina screenshot.
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        window.contentView = nil
    }
    #else
    /// Captures a `UIHostingController` in a window with `drawHierarchy`, at 3x like an iPhone.
    private func save<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme, dir: String, name: String) throws {
        let framed = view
            .padding(16)
            .frame(width: width)
            .background(FStyle.canvas(scheme))
            .environment(\.colorScheme, scheme)
        let host = UIHostingController(rootView: framed)
        host.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let size = host.sizeThatFits(in: CGSize(width: width, height: 10_000))
        // A window attached to the test host's scene draws; a scene-less one stays blank.
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = host.overrideUserInterfaceStyle
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image {
            if scene == nil || !host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) {
                host.view.layer.render(in: $0.cgContext)
            }
        }
        let data = try #require(image.pngData())
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        window.isHidden = true
    }
    #endif
}
