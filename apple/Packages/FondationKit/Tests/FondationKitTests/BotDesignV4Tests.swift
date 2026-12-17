import Foundation
import Testing
@testable import FondationKit

/// Design v4 words and rules shared by the iPhone and the Mac: the status word, the avatar tint,
/// what the approval card says, and the "Always allow" count.
@MainActor
struct BotDesignV4Tests {
    static func bot(status: String = "idle", name: String = "Ops", apps: [String] = ["com.apple.Safari"]) throws -> Bot {
        let list = apps.map { "\"\($0)\"" }.joined(separator: ",")
        let json = BotModelsTests.botJSON
            .replacingOccurrences(of: "\"waiting_approval\"", with: "\"\(status)\"")
            .replacingOccurrences(of: "\"Scout\"", with: "\"\(name)\"")
            .replacingOccurrences(of: "[\"com.apple.Safari\"]", with: "[\(list)]")
        return try BotModelsTests.decode(Bot.self, json)
    }

    static func item(_ id: String, run: String = "run_1", ordinal: UInt64, _ kind: [String: Any]) -> TurnItem {
        let json: [String: Any] = [
            "id": id, "thread_id": "thr_1", "run_id": run, "ordinal": ordinal,
            "created_at_ms": 1_797_290_000_000, "updated_at_ms": 1_797_290_000_000, "kind": kind,
        ]
        return try! JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    static func card(_ id: String, run: String = "run_1", ordinal: UInt64, title: String) -> TurnItem {
        item(id, run: run, ordinal: ordinal, ["type": "approval_request", "request_id": "botreq_\(id)", "title": title])
    }

    static func said(_ id: String, run: String = "run_1", ordinal: UInt64, _ text: String) -> TurnItem {
        item(id, run: run, ordinal: ordinal, ["type": "assistant_message", "text": text])
    }

    // MARK: Status word

    @Test func statusWordsAreTheFourOfTheDesign() {
        #expect(BotStatusWord.allCases.map(\.label) == ["Needs you", "Working", "Sleeping", "Paused"])
        #expect(BotStatusWord.allCases.filter(\.isNeedsYou) == [.needsYou])
    }

    @Test func statusWordFollowsTheBotState() {
        #expect(BotStatusWord.of(status: .waitingApproval, waiting: false, allStopped: false) == .needsYou)
        #expect(BotStatusWord.of(status: .blocked, waiting: false, allStopped: false) == .needsYou)
        #expect(BotStatusWord.of(status: .idle, waiting: true, allStopped: false) == .needsYou)
        #expect(BotStatusWord.of(status: .working, waiting: false, allStopped: false) == .working)
        #expect(BotStatusWord.of(status: .idle, waiting: false, allStopped: false) == .sleeping)
        #expect(BotStatusWord.of(status: .unknown("hibernating"), waiting: false, allStopped: false) == .sleeping)
        #expect(BotStatusWord.of(status: .paused, waiting: false, allStopped: false) == .paused)
        #expect(BotStatusWord.of(status: .stopped, waiting: false, allStopped: false) == .paused)
        #expect(BotStatusWord.of(status: .working, waiting: false, allStopped: true) == .paused)
        // A card waiting during a global stop still needs the user.
        #expect(BotStatusWord.of(status: .paused, waiting: true, allStopped: true) == .needsYou)
    }

    @Test func statusWordOfABot() throws {
        #expect(BotStatusWord.of(try Self.bot(status: "working"), waiting: false, allStopped: false) == .working)
        #expect(BotStatusWord.of(try Self.bot(status: "waiting_approval"), waiting: false, allStopped: false).isNeedsYou)
    }

    // MARK: Tint

    @Test func tintIsStableAndSpread() {
        #expect(BotTint.allCases.count == 8)
        #expect(BotTint.allCases.map(\.name) == ["sage", "slate", "sand", "clay", "mist", "plum", "stone", "ink"])
        #expect(BotTint.of(botId: "bot_1") == BotTint.of(botId: "bot_1"))
        let tints = Set((0..<64).map { BotTint.of(botId: "bot_\($0)") })
        #expect(tints.count >= 6)
        // FNV-1a of the empty id: the offset basis.
        #expect(BotTint.of(botId: "") == BotTint(rawValue: Int(2_166_136_261 % 8)))
    }

    // MARK: Approval card

    @Test func cardShowsTheBotsLatestMessageOfTheTurn() {
        let items = [
            Self.said("a0", run: "run_0", ordinal: 1, "Older turn."),
            Self.item("u1", ordinal: 2, ["type": "user_message", "text": "Summarize the invoices"]),
            Self.said("a1", ordinal: 3, "Looking."),
            Self.said("a2", ordinal: 4, "I'll read the invoices in Mail, then write the summary in TextEdit."),
            Self.card("c1", ordinal: 5, title: "open_app in com.apple.TextEdit"),
            Self.said("a3", ordinal: 6, "After the card."),
        ]
        #expect(BotApprovalCardText.message(for: items[4], in: items) == "I'll read the invoices in Mail, then write the summary in TextEdit.")
    }

    @Test func cardFallsBackToTheActionInPlainWords() {
        let card = Self.card("c1", ordinal: 5, title: "Open com.apple.TextEdit")
        let items = [Self.said("a0", run: "run_0", ordinal: 1, "Another turn."), Self.said("a1", ordinal: 2, "  "), card]
        #expect(BotApprovalCardText.message(for: card, in: items) == "Open TextEdit")
    }

    @Test func cardNamesAnAppNewForTheBot() throws {
        let ops = try Self.bot(name: "Ops", apps: ["com.apple.Mail"])
        let card = Self.card("c1", ordinal: 1, title: "type_text in com.apple.TextEdit")
        #expect(BotApprovalCardText.targetApp(card) == "com.apple.TextEdit")
        #expect(BotApprovalCardText.newAppLine(card, bot: ops) == "TextEdit is new for Ops")
        let allowed = try Self.bot(name: "Ops", apps: ["com.apple.textedit"])
        #expect(BotApprovalCardText.newAppLine(card, bot: allowed) == nil)
        #expect(BotApprovalCardText.newAppLine(Self.card("c2", ordinal: 2, title: "Wait"), bot: ops) == nil)
    }

    @Test func currentActionIsTheRunningStep() throws {
        let working = try Self.bot(status: "working")
        func page(_ items: [TurnItem]) throws -> TimelinePage {
            let thread = try BotModelsTests.decode(ThreadSummary.self, #"""
            {"id":"thr_1","project_id":"prj_bot_bot_1","title":"Ops","provider_instance_id":"claude","runtime_mode":"auto",
             "interaction_mode":"default","run_state":{"kind":"running","run_id":"run_1"},"last_seq":7,"pending_approvals":0,
             "diff_added":0,"diff_removed":0,"updated_at_ms":1}
            """#)
            return TimelinePage(thread: thread, items: items, hasEarlier: false, gapBeforeOrdinal: nil, totalItems: UInt64(items.count))
        }
        let step = Self.item("t1", ordinal: 2, ["type": "dynamic_tool", "title": "Reading invoices", "status": "in_progress"])
        #expect(BotCurrentAction.text(page: try page([Self.said("a1", ordinal: 1, "Ok."), step]), bot: working) == "Reading invoices")
        let done = Self.item("t2", ordinal: 3, ["type": "dynamic_tool", "title": "Read invoices", "status": "completed"])
        #expect(BotCurrentAction.text(page: try page([step, done]), bot: working) == nil)
        #expect(BotCurrentAction.text(page: try page([step]), bot: try Self.bot(status: "idle")) == nil)
        #expect(BotCurrentAction.text(page: nil, bot: working) == nil)
    }

    // MARK: Always allow

    @Test func secondGoOnTheSameAppOffersAlwaysAllow() throws {
        let suite = "BotDesignV4Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let c = BotGoCounter(defaults: defaults)
        let app = "com.apple.TextEdit"
        #expect(c.recordGo(botId: "bot_1", bundleId: app, requestId: "r1", alreadyAllowed: false) == false)
        #expect(c.offerRequestId(botId: "bot_1", bundleId: app) == nil)
        // Another bot, or another app, has its own count.
        #expect(c.recordGo(botId: "bot_2", bundleId: app, requestId: "r9", alreadyAllowed: false) == false)
        #expect(c.recordGo(botId: "bot_1", bundleId: "com.apple.Notes", requestId: "r8", alreadyAllowed: false) == false)
        // The key ignores case: the same app twice.
        #expect(c.recordGo(botId: "bot_1", bundleId: "com.apple.textedit", requestId: "r2", alreadyAllowed: false) == true)
        #expect(c.count(botId: "bot_1", bundleId: app) == 2)
        #expect(c.offers(botId: "bot_1", bundleId: app, requestId: "r2", alreadyAllowed: false))
        #expect(!c.offers(botId: "bot_1", bundleId: app, requestId: "r1", alreadyAllowed: false))
        #expect(!c.offers(botId: "bot_1", bundleId: app, requestId: "r2", alreadyAllowed: true))
        #expect(BotGoCounter.offerText(appName: "TextEdit") == "TextEdit approved twice.")
        c.reset(botId: "bot_1", bundleId: app)
        #expect(c.count(botId: "bot_1", bundleId: app) == 0)
        #expect(c.offerRequestId(botId: "bot_1", bundleId: app) == nil)
    }

    @Test func goOnAnAllowedAppIsNotCounted() throws {
        let suite = "BotDesignV4Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let c = BotGoCounter(defaults: defaults)
        #expect(c.recordGo(botId: "bot_1", bundleId: "com.apple.Mail", requestId: "r1", alreadyAllowed: true) == false)
        #expect(c.recordGo(botId: "bot_1", bundleId: "com.apple.Mail", requestId: "r2", alreadyAllowed: true) == false)
        #expect(c.count(botId: "bot_1", bundleId: "com.apple.Mail") == 0)
        #expect(BotGoCounter.countKey(botId: "bot_1", bundleId: "com.apple.Mail") == "fondation.bot.go.bot_1.com.apple.mail")
    }
}
