import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// The main chat (#28), as the daemon sends it: docs/specs/2026-12-23-main-chat.md.
struct MainChatDecodingTests {
    static let updatesItem = #"""
    {
      "id": "itm_0193", "thread_id": "thr_main_chat", "run_id": "main_chat", "ordinal": 14,
      "created_at_ms": 1798081276324, "updated_at_ms": 1798081276324,
      "kind": {
        "type": "chat_updates",
        "updates": [
          { "key": "req:apr_1", "event": "needs_decision",
            "thread_id": "thr_1", "title": "Ship the route",
            "project_id": "p_api", "project_name": "Api",
            "run_id": "run_1", "at_ms": 1798081276324,
            "decision": { "kind": "approval", "request_id": "apr_1", "question": "Run a shell command",
              "command": "git push origin main",
              "options": ["Approve once", "Approve for this session", "Decline"], "question_count": 1 } },
          { "key": "end:run_2", "event": "finished",
            "thread_id": "thr_2", "title": "Home page",
            "project_id": "p_web", "project_name": "Web",
            "run_id": "run_2", "at_ms": 1798081276324, "detail": "The page is ready.",
            "refs": [ { "item_id": "itm_9", "title": "Home",
              "media": [{ "media_type": "image", "hash_blake3": "ab12", "filename": "home.png",
                "mime": "image/png", "size_bytes": 48211, "width": 1170, "height": 2532 }] } ] }
        ],
        "more": 3
      }
    }
    """#

    static func item(_ json: String) throws -> TurnItem {
        try JSONDecoder().decode(TurnItem.self, from: Data(json.utf8))
    }

    static func item(updates: String) throws -> TurnItem {
        try item(#"{"id":"i","thread_id":"thr_main_chat","run_id":"main_chat","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"chat_updates","updates":[\#(updates)]}}"#)
    }

    @Test func anUpdatesItemReadsItsDecisionAndItsFiles() throws {
        let kind = try Self.item(Self.updatesItem).kind
        let updates = try #require(kind.updates?.all)
        #expect(updates.count == 2)
        #expect(kind.more == 3)

        let ask = updates[0]
        #expect(ask.happened == .needsDecision)
        #expect(ask.isOpen)
        #expect(ask.decision?.requestId == "apr_1")
        #expect(ask.decision?.command == "git push origin main")
        #expect(ask.decision?.options == ["Approve once", "Approve for this session", "Decline"])

        let end = updates[1]
        #expect(end.happened == .finished)
        #expect(!end.isOpen)
        #expect(end.detail == "The page is ready.")
        #expect(end.refs.first?.media.first?.hashBlake3 == "ab12")
        #expect(end.refs.first?.artifact == nil)
    }

    @Test func missingFieldsHaveTheContractsDefaults() throws {
        let u = try #require(try Self.item(updates: #"{"key":"k","event":"needs_decision","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5,"decision":{"kind":"plan","request_id":"itm_plan","question":"Plan"}}"#).kind.updates?.all.first)
        #expect(u.decision?.questionCount == 1)
        #expect(u.decision?.options == [])
        #expect(u.refs.isEmpty)
        #expect(try Self.item(updates: "").kind.more == nil)
    }

    @Test func aClearedRequestIsDone() throws {
        let u = try #require(try Self.item(updates: #"{"key":"k","event":"needs_decision","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5,"cleared_at_ms":9,"decision":{"kind":"approval","request_id":"a","question":"Q"}}"#).kind.updates?.all.first)
        #expect(!u.isOpen)
        #expect(u.clearedAtMs == 9)
    }

    @Test func theLineShowsNoMarkdownMarks() {
        #expect(ChatUpdateDTO.unmarked("Saved: **QUIC 0-RTT** in `net.rs`.") == "Saved: QUIC 0-RTT in net.rs.")
        #expect(ChatUpdateDTO.unmarked("2 ** 3 and a ` alone") == "2 ** 3 and a ` alone")
    }

    @Test func aFailureNeverShowsJSON() {
        #expect(MainChatWords.failure(#"{"error":{"message":"Rate limited"}}"#) == "Rate limited")
        #expect(MainChatWords.failure(#"{"error":{"details":{"hint":"This is"#) == "The provider returned an error.")
        #expect(MainChatWords.failure("Folder missing") == "Folder missing")
        #expect(MainChatWords.failure(nil) == nil)
    }

    @Test func anUnknownEventKeepsItsTitleAndDetail() throws {
        let u = try #require(try Self.item(updates: #"{"key":"k","event":"moved","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5,"detail":"To the other Mac"}"#).kind.updates?.all.first)
        #expect(u.happened == .other)
        #expect(u.title == "T")
        #expect(u.detail == "To the other Mac")
    }

    @Test func oneUnreadableUpdateDoesNotHideTheOthers() throws {
        let kind = try Self.item(updates: #"{"key":"bad","thread_id":7},{"key":"k","event":"failed","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5}"#).kind
        #expect(kind.updates?.all.map(\.key) == ["k"])
    }

    @Test func anItemWithoutUpdatesReadsAsBefore() throws {
        let i = try Self.item(#"{"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"assistant_message","text":"Hi"}}"#)
        #expect(i.kind.updates == nil)
        #expect(i.kind.more == nil)
    }

    static let overview = #"""
    { "at_ms": 1798081276324, "rev": "6f2c",
      "counts": { "waiting": 1, "blocked": 0, "failed": 0, "running": 2, "queued": 0, "finished": 5 },
      "chats": [
        { "thread_id": "thr_1", "title": "Ship the route", "project_id": "p_api", "project_name": "Api",
          "state": "waiting", "since_ms": 1798081270000,
          "waits_for": [{ "kind": "approval", "request_id": "apr_1", "question": "Run a shell command", "command": "git push" }],
          "started_by_main_chat": false, "queued_messages": 0 },
        { "thread_id": "thr_2", "title": "Tests", "project_id": "p_api", "project_name": "Api",
          "state": "running", "since_ms": 1798081260000, "started_by_main_chat": true, "queued_messages": 2 },
        { "thread_id": "thr_3", "title": "Docs", "project_id": "p_api", "project_name": "Api",
          "state": "dreaming", "since_ms": 1798081250000, "started_by_main_chat": false, "queued_messages": 0 }
      ], "more": 4 }
    """#

    @Test func theLiveViewReadsAndGroupsInTheDaemonsOrder() throws {
        let o = try JSONDecoder().decode(MainChatOverview.self, from: Data(Self.overview.utf8))
        #expect(o.more == 4)
        #expect(o.chats[0].waitsFor.first?.question == "Run a shell command")
        #expect(o.chats[2].phase == .running, "an unknown state reads as running")
        let sections = o.sections
        #expect(sections.map(\.state) == [.waiting, .running])
        #expect(sections[1].chats.map(\.threadId) == ["thr_2", "thr_3"])
        #expect(sections[0].count == 1)
    }

    @Test func theSummaryLineSaysWhatNeedsThePersonFirst() {
        #expect(MainChatWords.summary(["waiting": 1, "running": 2, "finished": 5]) == "1 needs you, 2 running")
        #expect(MainChatWords.summary(["waiting": 3, "blocked": 1, "failed": 2]) == "3 need you, 2 failed")
        #expect(MainChatWords.summary(["finished": 5]) == "5 finished")
        #expect(MainChatWords.summary(["finished": 0]) == nil)
        #expect(MainChatWords.summary([:]) == nil)
        #expect(MainChatWords.headline(["waiting": 1, "running": 2, "finished": 5]) == "1 needs you")
        #expect(MainChatWords.headline(["finished": 5]) == nil)
    }

    @Test func theStatusSaysWhatToOffer() throws {
        func status(_ s: String) throws -> MainChatStatus { try JSONDecoder().decode(MainChatStatus.self, from: Data(s.utf8)) }
        #expect(try status(#"{"enabled":false,"name":"Main chat","thread_id":null}"#).offer == .open)
        #expect(try status(#"{"enabled":false,"name":"Main chat"}"#).offer == .open)
        #expect(try status(#"{"enabled":true,"name":"Main chat","thread_id":"thr_main_chat"}"#).offer == .on)
        #expect(try status(#"{"enabled":false,"name":"Main chat","thread_id":"thr_main_chat"}"#).offer == .off)
    }

    @Test func aRequestOfAnotherChatIsRebuiltFromTheEntry() throws {
        let updates = try #require(try Self.item(Self.updatesItem).kind.updates?.all)
        let card = try #require(updates[0].requestItem(fetched: nil))
        #expect(card.threadId == "thr_1")
        #expect(card.kind.type == "approval_request")
        #expect(card.kind.requestId == "apr_1")
        #expect(card.kind.title == "Run a shell command")
        #expect(card.kind.command == "git push origin main")
        #expect(updates[1].requestItem(fetched: nil) == nil)
    }

    @Test func aFormOrASecretWaitsForTheRealRequest() throws {
        let form = try #require(try Self.item(updates: #"{"key":"k","event":"needs_decision","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5,"decision":{"kind":"user_input","request_id":"q","question":"First","options":["a"],"question_count":3}}"#).kind.updates?.all.first)
        #expect(form.requestItem(fetched: nil) == nil)
        let secret = try #require(try Self.item(updates: #"{"key":"k","event":"needs_decision","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5,"decision":{"kind":"secret","request_id":"s","question":"Token"}}"#).kind.updates?.all.first)
        #expect(secret.requestItem(fetched: nil) == nil)
        let one = try #require(try Self.item(updates: #"{"key":"k","event":"needs_decision","thread_id":"t","title":"T","project_id":"p","project_name":"P","run_id":"r","at_ms":5,"decision":{"kind":"user_input","request_id":"q","question":"Which database?","options":["sqlite","postgres"]}}"#).kind.updates?.all.first)
        let item = try #require(one.requestItem(fetched: nil))
        #expect(item.kind.prompt == "Which database?")
        #expect(item.kind.options == ["sqlite", "postgres"])
        #expect(ChildQuestion.of(item) == .row(question: nil))
    }

    @Test func aLimitThatEndsAnotherDaySaysTheDay() throws {
        let now = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9)))
        func words(in hours: Double) -> String {
            MainChatWords.limit(Int64((now.timeIntervalSince1970 + hours * 3600) * 1000), now: now)
        }
        #expect(!words(in: 2).contains("24"), "today: the time alone")
        #expect(words(in: 72).contains("27"), "three days away: the day too")
    }
}

/// The card above the composer: it holds every request that waits, whatever the conversation shows.
struct MainChatAskTests {
    private func overview(_ chats: String) throws -> MainChatOverview {
        try JSONDecoder().decode(MainChatOverview.self, from: Data(#"{"at_ms":9,"rev":"a","counts":{},"chats":[\#(chats)]}"#.utf8))
    }

    private func chat(_ id: String, since: Int, waits: String) -> String {
        #"{"thread_id":"\#(id)","title":"Chat \#(id)","project_name":"Api","state":"waiting","since_ms":\#(since),"waits_for":[\#(waits)]}"#
    }

    private func entry(_ request: String, chat: String, at ms: Int) throws -> ChildRequestEntry {
        try JSONDecoder().decode(ChildRequestEntry.self, from: Data(#"{"thread_id":"\#(chat)","title":"Chat \#(chat)","item":{"id":"i_\#(request)","thread_id":"\#(chat)","run_id":"r","ordinal":1,"created_at_ms":\#(ms),"updated_at_ms":\#(ms),"kind":{"type":"user_input_request","request_id":"\#(request)","prompt":"The real one"}}}"#.utf8))
    }

    private let command = #"{"kind":"approval","request_id":"apr","question":"Run a command","command":"git push"}"#
    private let question = #"{"kind":"user_input","request_id":"ask","question":"Which database?","options":["sqlite"]}"#
    private let plan = #"{"kind":"plan","request_id":"itm_plan","question":"Split the file"}"#

    @Test func everyRequestThatWaitsHasItsCardOldestFirst() throws {
        let now = try overview([chat("b", since: 20, waits: command), chat("a", since: 10, waits: question)].joined(separator: ","))
        let asks = MainChatAsk.all(now, requests: [], items: [:])
        #expect(asks.map(\.id) == ["ask", "apr"])
        #expect(asks.map(\.threadId) == ["a", "b"])
        #expect(asks[1].item.kind.command == "git push")
    }

    @Test func theRealRequestTakesThePlaceOfTheRebuiltOne() throws {
        let asks = MainChatAsk.all(try overview(chat("a", since: 10, waits: question)), requests: [try entry("ask", chat: "a", at: 11)], items: [:])
        #expect(asks.map(\.item.kind.prompt) == ["The real one"])
    }

    @Test func aPlanWaitsForItsItemThenShows() throws {
        let now = try overview(chat("a", since: 10, waits: plan))
        #expect(MainChatAsk.all(now, requests: [], items: [:]).isEmpty)
        let item = try MainChatDecodingTests.item(#"{"id":"itm_plan","thread_id":"a","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"proposed_plan","markdown":"1. Split"}}"#)
        #expect(MainChatAsk.all(now, requests: [], items: ["itm_plan": item]).map(\.item.id) == ["itm_plan"])
    }

    @Test func aRequestTheLiveViewLeavesOutStillShows() throws {
        #expect(MainChatAsk.all(try overview(""), requests: [try entry("q", chat: "sub", at: 5)], items: [:]).map(\.id) == ["q"])
        #expect(MainChatAsk.all(nil, requests: [], items: [:]).isEmpty)
    }

    @Test func theCardOnScreenStaysUntilItIsAnswered() throws {
        let one = MainChatAsk.all(try overview(chat("b", since: 20, waits: command)), requests: [], items: [:])
        #expect(MainChatAsk.index(one, shown: nil) == 0)
        let two = MainChatAsk.all(try overview([chat("b", since: 20, waits: command), chat("a", since: 10, waits: question)].joined(separator: ",")), requests: [], items: [:])
        #expect(MainChatAsk.index(two, shown: "apr") == 1, "an older request that comes late does not take its place")
        #expect(MainChatAsk.index(two, shown: "answered") == 0)
        #expect(MainChatAsk.index([], shown: "apr") == nil)
    }

    /// Every card starts at the edge of the panel: no frame in the frame.
    @MainActor @Test(arguments: [true, false]) func aCardOnThePanelDrawsNoFrameOfItsOwn(onPanel: Bool) throws {
        func width(_ card: some View) throws -> Int {
            try #require(ImageRenderer(content: card.environment(\.requestCardFills, onPanel)).cgImage).width
        }
        let content = Color.white.frame(width: 100, height: 20)
        #expect(try width(content.modifier(ApprovalCardSurface())) == (onPanel ? 100 : 100 + 2 * Int(ApprovalMetrics.padding)))
        #expect(try width(content.modifier(RequestCardFrame(padding: 14, border: .black))) == (onPanel ? 100 : 128))
    }
}

/// What the lists show, and which device `main_chat.open` moves.
@MainActor
struct MainChatCenterTests {
    private func center() throws -> MainChatCenter {
        let name = "main-chat-tests-\(UUID().uuidString)"
        return MainChatCenter(defaults: try #require(UserDefaults(suiteName: name)))
    }

    private func status(_ json: String) throws -> MainChatStatus {
        try JSONDecoder().decode(MainChatStatus.self, from: Data(json.utf8))
    }

    private func thread(_ id: String, _ title: String) throws -> ThreadSummary {
        try JSONDecoder().decode(ThreadSummary.self, from: Data(#"{"id":"\#(id)","project_id":"p","title":"\#(title)","provider_instance_id":"claude","runtime_mode":"auto","interaction_mode":"default","run_state":{"kind":"idle"},"pinned":true,"last_seq":1,"pending_approvals":0,"diff_added":0,"diff_removed":0,"updated_at_ms":1}"#.utf8))
    }

    @Test func theListOffersItThenShowsItThenLetsItGo() throws {
        let center = try center()
        let main = try thread(MainChat.threadId, "Overview")
        let other = try thread("thr_1", "Other")
        #expect(center.entry([other]) == .none, "nothing known, nothing shown")

        center.keep(try status(#"{"enabled":false,"name":"Main chat","thread_id":null}"#))
        #expect(center.entry([other]) == .offer(name: "Main chat"))

        center.keep(try status(#"{"enabled":true,"name":"Main chat","thread_id":"thr_main_chat"}"#))
        #expect(center.entry([other, main]) == .chat(name: "Overview", thread: main))
        #expect(center.owns(main))
        #expect(!center.owns(other))

        center.keep(try status(#"{"enabled":false,"name":"Main chat","thread_id":"thr_main_chat"}"#))
        #expect(center.entry([other, main]) == .none)
        #expect(!center.owns(main), "off, it is a chat like the others")
    }

    @Test func aChatOpensOnlyOnTheDeviceTheEventNames() {
        let event: [String: Any] = ["type": "main_chat.open", "device_id": "phone", "thread_id": "thr_1"]
        #expect(MainChatCenter.chatToOpen(event, deviceId: "phone") == "thr_1")
        #expect(MainChatCenter.chatToOpen(event, deviceId: "mac") == nil)
        #expect(MainChatCenter.chatToOpen(["thread_id": "thr_1"], deviceId: "phone") == nil)
        #expect(MainChatCenter.chatToOpen(nil, deviceId: "phone") == nil)
    }

    @Test func onlyARequestReadsTheLiveViewAgain() {
        #expect(MainChatCenter.isRequest(["kind": ["type": "approval_request"]]))
        #expect(MainChatCenter.isRequest(["kind": ["type": "user_input_request"]]))
        #expect(!MainChatCenter.isRequest(["kind": ["type": "assistant_message"]]))
        #expect(!MainChatCenter.isRequest(nil))
    }
}
