import FondationWidgetCore
import SwiftUI
import Testing
@testable import FondationKit

/// #2, docs/specs/2026-12-23-secret-approval.md: the card that asks to use a saved password, its
/// answers, the question "which item", and the uses that are always allowed. Names only: no value
/// exists on this side.
@MainActor
@Suite(.serialized)
struct SecretApprovalTests {
    static let title = #"OnePass: Fondation would like to use "Supabase (Soma)" for app.supabase.com"#
    static let detail = "Values: username, password\nVault: Private\nAsked by: an agent in Soma\nReason it gave: Open the dashboard"
    static let commandTitle = #"1Password: Fondation would like to use "Stripe test key" for a command the agent runs"#
    static let unlockTitle = "1Password is locked"
    static let unlockDetail = "Needed for: app.supabase.com\nValues: username, password\nAsked by: an agent in Soma\nReason it gave: Open the dashboard"
    static let commandDetail = "Values: API token\nVault: Work\nSite: api.stripe.com\nAsked by: an agent in Soma\nReason it gave: Run the billing tests"

    static let list = """
    {"pending":[
      {"request_id":"secapr_page","kind":"approve","session":"t1","requester":{"key":"project:p1","title":"an agent in Soma"},
       "title":"T","detail":"D","source":"onepass","source_title":"OnePass","item":"Supabase (Soma)","vault":"Private",
       "site":"app.supabase.com","destination":"page","fields":["username","password"],
       "choices":["once","session","always","deny"],"items":[],"created_ms":1766500000000},
      {"request_id":"secapr_command","kind":"approve","session":"t1","requester":{"key":"project:p1","title":"an agent in Soma"},
       "title":"T","detail":"D","source":null,"source_title":null,"item":null,"vault":null,"site":null,
       "destination":"process","fields":[],"choices":["once","session","always","later","deny"],"items":[],"created_ms":1},
      {"request_id":"secapr_unnamed","kind":"approve","session":"t1","requester":{"key":"bot:b1","title":"the bot Ops"},
       "destination":"page","choices":["once","deny"]},
      {"request_id":"secapr_which","kind":"choose","session":"t1","requester":{"key":"thread:t1","title":"an agent in this chat"},
       "destination":"page","choices":[],"items":[{"title":"A","source":"onepass","source_title":"OnePass","vault":null,"account":null}]},
      {"request_id":"secapr_unlock_1","kind":"unlock","session":"t1","requester":{"key":"project:p1","title":"an agent in Soma"},
       "source":"onepassword","source_title":"1Password","destination":"page","choices":["unlock","deny"],"items":[]},
      {"request_id":7}],
     "always":[
      {"id":"sag_1","requester":"project:p1","requester_title":"an agent in Soma","source":"onepass","source_title":"OnePass",
       "item_id":"i1","item":"Supabase (Soma)","destination":"page:supabase.com","destination_title":"app.supabase.com",
       "fields":["password","username"],"created_ms":1766500000000},
      {"id":"sag_2","requester":"bot:b1","requester_title":"the bot Ops","item":"Stripe test key","destination":"process",
       "destination_title":"a command","fields":[],"created_ms":1}]}
    """

    static func decode(_ json: String = list) throws -> SecretApprovalList {
        try JSONDecoder().decode(SecretApprovalList.self, from: Data(json.utf8))
    }

    static func item(_ kind: String) throws -> TurnItem {
        let json = #"{"id":"i","thread_id":"t1","run_id":"r","ordinal":3,"created_at_ms":1,"updated_at_ms":1,"kind":\#(kind)}"#
        return try JSONDecoder().decode(TurnItem.self, from: Data(json.utf8))
    }

    static func card(id: String = "secapr_page", title: String = title, detail: String = detail, decision: String = "null") throws -> TurnItem {
        let text = { (s: String) in String(decoding: try! JSONEncoder().encode(s), as: UTF8.self) }
        return try item(#"{"type":"approval_request","request_id":"\#(id)","title":\#(text(title)),"command":\#(text(detail)),"subagent_name":"an agent in Soma","decision":\#(decision)}"#)
    }

    // MARK: Decoding

    @Test func decodesEveryCard() throws {
        let l = try Self.decode()
        #expect(l.pending.map(\.requestId) == ["secapr_page", "secapr_command", "secapr_unnamed", "secapr_which", "secapr_unlock_1"], "an entry that does not decode is left out")
        #expect(l.pending[0].choices == [.once, .session, .always, .decline])
        // An unknown answer is not guessed, and a command is allowed once whatever the daemon says.
        #expect(l.pending[1].choices == [.once, .decline])
        #expect(l.pending[2].choices == [.once, .decline])
        #expect(l.pending[3].kind == "choose" && l.pending[3].choices.isEmpty)
        #expect(l.pending[4].kind == "unlock" && l.pending[4].choices == [.decline])
        #expect(l.always.map(\.item) == ["Supabase (Soma)", "Stripe test key"])
        #expect(l.always[0].line == "Every agent in Soma, all of supabase.com", "what is allowed, as the menu said it")
        #expect(l.always[1].line == "The bot Ops, a command")
        let empty = try Self.decode("{}")
        #expect(empty.pending.isEmpty && empty.always.isEmpty)
    }

    @Test func decodesTheDecisions() throws {
        #expect(try Self.card(decision: #""approve_always""#).kind.decision == .approveAlways)
        #expect(try Self.card(decision: #""approve_session""#).kind.decision == .approveSession)
        #expect(try Self.card(decision: #""approve_once""#).kind.decision == .approveOnce)
        #expect(try Self.card(decision: #"{"deny":{"feedback":"timeout"}}"#).kind.decision?.expired == true)
        #expect(ApprovalDecisionValue.approveAlways.outcomeWord == "Always allowed")
        let sent = try JSONEncoder().encode([ApprovalDecisionValue.approveAlways])
        #expect(String(decoding: sent, as: UTF8.self) == #"["approve_always"]"#)
    }

    /// An ordinary approval, as every daemon sends it, keeps its card and its three answers.
    @Test func otherCardsStayAsTheyAre() throws {
        let old = try Self.item(#"{"type":"approval_request","request_id":"req_1","title":"Run a command","command":"git push"}"#)
        #expect(!old.isSecretApproval && old.secretApprovalTitle == nil && old.secretApprovalShortTitle == nil)
        #expect(ThreadStatusLine.approvalTarget(old) == "git push")
        #expect(ApprovalActions(subject: .command, requestId: "req_1", choices: [.always], disabled: false) { _ in }.secretChoices == nil)
        #expect(SecretApprovalID.narrowed(.session, requestId: "req_1") == .session)
        #expect(ApprovalVerb.more(for: .command) == [.allowOnce, .allowSession, .declineWithNote])
    }

    /// The owner is asked before a lasting answer leaves. A refusal, or no answer, sends nothing.
    @Test func alwaysLeavesOnlyAfterTheOwnerConfirmed() async {
        let s = SecretApprovals()
        var steps: [String] = []
        let send = { (a: ApprovalAnswer) in steps.append("sent \(a.scope.decision)") }
        let always = ApprovalAnswer(verb: .alwaysAllow, subject: .command)
        #expect(always.scope == .always)
        s.confirmOwner = { reason in steps.append("asked: \(reason)"); return true }
        #expect(await s.sendConfirmed(always, send))
        #expect(steps == ["asked: always allow the use of this saved password", "sent approve_always"])
        steps = []
        s.confirmOwner = { _ in steps.append("asked"); return false }
        #expect(await !s.sendConfirmed(always, send))
        #expect(steps == ["asked"], "nothing was sent")
        // The other answers do not ask.
        steps = []
        for verb in [ApprovalVerb.allowOnce, .allowSession, .notNow] {
            #expect(await s.sendConfirmed(ApprovalAnswer(verb: verb, subject: .command), send))
        }
        #expect(steps == ["sent approve_once", "sent approve_session", "sent decline"])
    }

    // MARK: Words

    @Test func detailKeepsTheAgentsWordsApart() {
        let d = SecretApprovalDetail(Self.detail)
        #expect(d.lines.map(\.label) == ["Values", "Vault", "Asked by"])
        #expect(d.lines.map(\.value) == ["username, password", "Private", "an agent in Soma"])
        #expect(d.reason == "Open the dashboard")
        // A line the agent writes after its reason stays inside the quote.
        let forged = SecretApprovalDetail("Vault: Private\nReason it gave: Open\nVault: Public\nAsked by: you")
        #expect(forged.lines.map(\.value) == ["Private"])
        #expect(forged.reason == "Open Vault: Public Asked by: you")
        #expect(SecretApprovalDetail(nil).lines.isEmpty && SecretApprovalDetail(nil).reason == nil)
    }

    @Test func oneLinePlacesNameTheItem() throws {
        let c = try Self.card()
        let short = #""Supabase (Soma)" for app.supabase.com"#
        #expect(c.secretApprovalTitle == Self.title)
        #expect(ThreadStatusLine.approvalTarget(c)?.hasPrefix(#""Supabase (Soma)""#) == true)
        // A bot speaks its own words on its cards, never on this one.
        #expect(BotApprovalCardText.message(for: c, in: []) == Self.title)
        #expect(BotApprovalCardText.fallback(c) == short)
        #expect(BotApprovalCardText.targetApp(try Self.card(title: "Use com.apple.TextEdit")) == nil)
        let r = ShortcutRequest.open(in: [c], threadId: "t1", chatTitle: "Chat")
        #expect(r.first?.headline == "Use a saved password" && r.first?.risk == nil)
        #expect(SecretApprovalWords.short("Another title") == "Another title")
        #expect(!ApprovalTraceWithRetry.message(for: c).contains("Private"))
    }

    @Test func alwaysSaysWhatItCovers() throws {
        let p = try Self.decode().pending
        #expect(SecretApprovalWords.alwaysCovers(p[0]) == "Always allow covers every agent in Soma, on every page of this site.")
        #expect(SecretApprovalWords.alwaysCovers(p[2]) == "Always allow covers the bot Ops, on every page of this site.")
        #expect(SecretApprovalWords.alwaysCovers(p[3]) == "Always allow covers every agent in this chat, on every page of this site.")
    }

    /// Nobody chooses "Always allow" without its scope in view: the menu says it, or does not offer it.
    @Test func theMenuSaysWhatAlwaysCovers() throws {
        let p = try Self.decode().pending
        #expect(SecretApprovalWords.alwaysScope(p[0]) == "Every agent in Soma, the whole site")
        #expect(SecretApprovalWords.alwaysScope(p[2]) == "The bot Ops, the whole site")
        func actions(_ scope: String?) -> ApprovalActions {
            ApprovalActions(subject: .command, requestId: "secapr_x", choices: ApprovalScope.allCases, alwaysScope: scope, disabled: false) { _ in }
        }
        #expect(actions("Every agent in Soma, the whole site").moreVerbs == [.allowSession, .alwaysAllow])
        #expect(actions("Every agent in Soma, the whole site").menuScope(.alwaysAllow) == "Every agent in Soma, the whole site")
        #expect(actions(nil).moreVerbs == [.allowSession])
    }

    // MARK: A locked password manager

    @Test func aLockedManagerIsUnlockedNotAllowed() throws {
        let id = "secapr_unlock_1"
        let c = try Self.card(id: id, title: Self.unlockTitle, detail: Self.unlockDetail)
        #expect(SecretApprovalID.isUnlock(id) && SecretApprovalID.matches(id) && !SecretApprovalID.isUnlock("secapr_1"))
        #expect(ApprovalVerb.primary(requestId: id) == .unlock)
        #expect(ApprovalVerb.primary(requestId: "secapr_1") == .allowOnce && ApprovalVerb.primary(requestId: "req_1") == .allow)
        #if os(macOS)
        #expect(ApprovalVerb.unlock.title() == "Unlock")
        #endif
        #expect(ApprovalAnswer(verb: .unlock, subject: .bot).scope == .once)
        let a = ApprovalActions(subject: .command, requestId: id, choices: [.decline], disabled: false) { _ in }
        #expect(a.primary == .unlock && ApprovalVerb.moreForSecret(choices: a.secretChoices ?? []).isEmpty)
        #expect(ShortcutRequest.open(in: [c], threadId: "t1", chatTitle: "Chat").first?.headline == "Unlock a password manager")
        #expect(SecretApprovalDetail(Self.unlockDetail).lines.map(\.label) == ["Needed for", "Values", "Asked by"])
        // The gray line never says that something was allowed.
        func word(_ d: ApprovalDecisionValue, _ id: String) -> String { ApprovalTraceLine(decision: d, action: "", requestId: id).word }
        #expect(word(.approveOnce, id) == "Unlock requested")
        #expect(word(.deny(feedback: nil), id) == "Declined" && word(.deny(feedback: "timeout"), id) == "Expired")
        #expect(word(.approveOnce, "secapr_1") == "Allowed")
    }

    // MARK: Answers

    @Test func answersFollowTheChoices() {
        func verbs(_ choices: [ApprovalScope]?) -> [ApprovalVerb] {
            let a = ApprovalActions(subject: .command, requestId: "secapr_x", choices: choices, disabled: false) { _ in }
            return ApprovalVerb.secretButtons + ApprovalVerb.moreForSecret(choices: a.secretChoices ?? [])
        }
        #expect(verbs([.once, .session, .always, .decline]).map { $0.title() } == ["Not now", "Allow once", "Allow for this session", "Always allow"])
        #expect(verbs([.once, .decline]) == [.notNow, .allowOnce])
        // Not known yet, or a daemon that did not answer: the narrow answers only.
        #expect(verbs(nil) == [.notNow, .allowOnce])
        #expect(ApprovalAnswer(verb: .alwaysAllow, subject: .command).scope.mode == "always")
        #expect(ApprovalAnswer(verb: .alwaysAllow, subject: .bot).scope.decision == "approve_always")
        #expect(ApprovalAnswer(verb: .notNow, subject: .command).feedback == nil)
    }

    @Test func aNotificationNeverAllowsMoreThanOnce() {
        #expect(SecretApprovalID.narrowed(.session, requestId: "secapr_x") == .once)
        #expect(SecretApprovalID.narrowed(.always, requestId: "secapr_x") == .once)
        #expect(SecretApprovalID.narrowed(.decline, requestId: "secapr_x") == .decline)
        let p = ApprovalNotificationPayload.parse([ApprovalNotificationPayload.secretKey: Self.title])
        #expect(p.secret == Self.title && p.command == nil)
    }

    /// The question "which item" is the ordinary form: no free text, the option's value is sent.
    @Test func whichItemSendsTheValue() throws {
        let q = try Self.item(#"{"type":"user_input_request","request_id":"secapr_which","dismissible":true,"questions":[{"id":"item","header":"Password manager","question":"Which item should Fondation use for app.supabase.com?","options":[{"label":"Supabase","description":"OnePass, vault Private","value":"0"},{"label":"Supabase","description":"Fondation vault","value":"1"},{"label":"None of these","description":"Type the value instead","value":"none"}],"multi_select":false,"allow_custom_answer":false,"required":true}]}"#)
        let question = try #require(q.kind.questions?.first)
        #expect(!question.allowsCustomAnswer && q.kind.dismissible == true)
        #expect(question.options.map(\.answerValue) == ["0", "1", "none"], "two items can share a title")
    }

    // MARK: Routes

    @Test func aQuestionOutsideAnyTurnIsStillOpen() throws {
        func item(_ run: String) throws -> TurnItem {
            try JSONDecoder().decode(TurnItem.self, from: Data(#"{"id":"i","thread_id":"t","run_id":"\#(run)","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"user_input_request","request_id":"secapr_w"}}"#.utf8))
        }
        func state(_ json: String) throws -> RunStateDTO { try JSONDecoder().decode(RunStateDTO.self, from: Data(json.utf8)) }
        let idle = try state(#"{"kind":"idle"}"#), waiting = try state(#"{"kind":"awaiting_input","run_id":"r1"}"#)
        #expect(PendingRequest.isLive(try item("secret"), runState: idle))
        #expect(PendingRequest.isLive(try item("r1"), runState: waiting))
        #expect(!PendingRequest.isLive(try item("r1"), runState: idle))
        #expect(!PendingRequest.isLive(try item("r0"), runState: waiting))
    }

    private func service(_ replies: @escaping (URLRequest) -> (Int, String)) -> SecretApprovals {
        let s = SecretApprovals()
        s.send = { req in
            let (code, body) = replies(req)
            return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
        return s
    }

    private let base = URL(string: "http://127.0.0.1:9")!

    @Test func revokesOneAndAll() async {
        var calls: [String] = []
        var left = Self.list
        let s = service { req in
            calls.append("\(req.httpMethod!) \(req.url!.path)")
            if req.httpMethod == "DELETE" {
                left = #"{"pending":[],"always":[]}"#
                return req.url!.path.hasSuffix("sag_1") ? (204, "") : (200, #"{"revoked":1}"#)
            }
            return (200, left)
        }
        await s.refresh(base)
        #expect(s.always.count == 2)
        await s.revoke(s.always[0], base)
        #expect(calls.contains("DELETE /api/device-connectors/secret-approvals/sag_1"))
        #expect(s.always.isEmpty && s.error == nil)
        await s.revokeAll(base)
        #expect(calls.contains("DELETE /api/device-connectors/secret-approvals"))
    }

    @Test func aFailedRevokeKeepsTheRowAndSaysSo() async throws {
        let s = service { $0.httpMethod == "DELETE" ? (500, "") : (200, Self.list) }
        await s.refresh(base)
        await s.revoke(s.always[0], base)
        #expect(s.always.count == 2 && s.error != nil)
        // Already removed on another device: done, not an error.
        let gone = service { $0.httpMethod == "DELETE" ? (404, "") : (200, "{}") }
        gone.apply(try Self.decode())
        await gone.revoke(gone.always[0], base)
        #expect(gone.always.isEmpty && gone.error == nil)
    }

    @Test func anOlderDaemonHasNoList() async {
        let s = service { _ in (404, "") }
        #expect(await s.refresh(base) == false)
        #expect(s.always.isEmpty && s.cards.isEmpty)
    }

    @Test func extensionAnswers() async {
        let notices = ExtensionNotices()
        var bodies: [String] = []
        notices.send = { req in
            bodies.append(String(decoding: req.httpBody ?? Data(), as: UTF8.self))
            return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let n = ExtensionNotices.approvalNotice(requestId: "secapr_e", extensionName: "Echo", title: "T", detail: nil)
        #expect(n.actions.map(\.title) == ["Not now", "Allow once"], "one use at a time")
        let scopes = n.actions.compactMap { ExtensionNotices.scope($0.id) }
        #expect(scopes == [.decline, .once])
        for s in scopes { _ = await notices.answer(extensionId: "e", requestId: "secapr_e", scope: s) }
        #expect(bodies == [#"{"approved":false}"#, #"{"approved":true}"#])
        #expect(ExtensionNotices.scope(ApprovalScope.session.decision) == nil)
    }

    // MARK: Pictures

    /// Every state in light, dark and large text, when FONDATION_RENDER_DIR is set.
    @Test func renderCards() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        SecretApprovals.shared.apply(try Self.decode())
        let states: [(String, TurnItem)] = [
            ("page", try Self.card()),
            ("command", try Self.card(id: "secapr_command", title: Self.commandTitle, detail: Self.commandDetail)),
            ("unnamed", try Self.card(id: "secapr_unnamed", title: #"OnePass: Fondation would like to use "Supabase (Soma)" for a page in the browser"#,
                                      detail: "Values: password\nAsked by: the bot Ops")),
            ("unlock", try Self.card(id: "secapr_unlock_1", title: Self.unlockTitle, detail: Self.unlockDetail)),
            ("unlock-answered", try Self.card(id: "secapr_unlock_1", title: Self.unlockTitle, detail: Self.unlockDetail, decision: #""approve_once""#)),
            ("always-allowed", try Self.card(decision: #""approve_always""#)),
            ("declined", try Self.card(decision: #"{"deny":{"feedback":null}}"#)),
        ]
        for (name, item) in states {
            for dark in [false, true] {
                for large in [false, true] {
                    let scheme: ColorScheme = dark ? .dark : .light
                    let view = TimelineApprovalRow(item: item, callbacks: TurnItemCallbacks())
                        .padding(16).frame(width: 560)
                        .background(FStyle.canvas(scheme))
                        .environment(\.colorScheme, scheme)
                        .environment(\.dynamicTypeSize, large ? .accessibility2 : .large)
                    let r = ImageRenderer(content: view)
                    r.scale = 2
                    guard let img = r.cgImage else { continue }
                    let file = URL(fileURLWithPath: dir).appendingPathComponent("secret-\(name)-\(dark ? "dark" : "light")\(large ? "-large" : "").png")
                    let dest = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
                    CGImageDestinationAddImage(dest, img, nil)
                    CGImageDestinationFinalize(dest)
                }
            }
        }
    }
}
