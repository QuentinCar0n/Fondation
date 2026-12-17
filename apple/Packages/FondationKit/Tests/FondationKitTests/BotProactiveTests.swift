import Foundation
import Testing
@testable import FondationKit

/// Proactive bots (docs/bots/SPEC.md section 13): the settings and Today feed as the daemon
/// sends them (`crates/fondation-bots/src/proactive`), the text helpers of the screens, the
/// notice decision, and the routes the client calls.
@MainActor
@Suite(.serialized)
struct BotProactiveTests {
    nonisolated static let local = URL(string: "http://127.0.0.1:7481")!

    nonisolated static let feedJSON = Data(#"""
    {"botId":"bot_a","generatedAt":1765890000000,
     "proactive":{"enabled":true,"heartbeatMinutes":30,"quietNow":false,"nextCheckAt":1765890720000},
     "needsYou":[
       {"kind":"approval","requestId":"botreq_1","threadId":"thr_1","title":"click on this Mac","detail":"Mail","openedAt":1},
       {"kind":"memory","id":"sug_1","text":"Prefers meetings after 10:00","reason":"declined 3 invites","status":"pending","createdAt":2},
       {"kind":"loop","id":"loop_1","title":"Follow up with the landlord","dueAt":1765880000000,"status":"open","createdAt":3},
       {"kind":"future_kind","id":"x"}
     ],
     "done":[
       {"id":"pro_1","kind":"proactive","at":1765880000000,"title":"Ops finished the build","text":"Ops finished the build. 2 flaky tests.","inboxId":"inb_1","deliveredVia":"imessage"},
       {"id":"pro_2","kind":"briefing","at":1765870000000,"title":"Morning briefing","text":"3 meetings","inboxId":"inb_2","deliveredVia":"app"},
       {"id":"inb_3","kind":"turn","at":1765860000000,"title":"Rename the files","inboxId":"inb_3","source":"app"}
     ],
     "quietChecks":{"count":6,"since":1765850000000},
     "upcoming":{"nextCheckAt":1765890720000,"morningBriefingAt":null,"eveningBriefingAt":1765904400000,
       "quietHours":{"enabled":true,"start":"22:00","end":"08:00"},
       "schedules":[{"id":"sch_1","title":"Nightly build"}],
       "loops":[{"id":"loop_2","title":"Renew passport","status":"open","createdAt":4}]}}
    """#.utf8)

    // MARK: Decoding

    @Test func decodesTheTodayFeed() throws {
        let f = try JSONDecoder().decode(BotTodayFeed.self, from: Self.feedJSON)
        #expect(f.botId == "bot_a")
        #expect(f.proactive.enabled)
        // The unknown kind is skipped, the others keep their order.
        #expect(f.needsYou.map(\.id) == ["approval:botreq_1", "memory:sug_1", "loop:loop_1"])
        if case .approval(let c) = f.needsYou[0] {
            #expect(c.threadId == "thr_1")
            #expect(c.detail == "Mail")
        } else { Issue.record("approval first") }
        #expect(f.done.count == 3)
        #expect(f.done[0].deliveredVia == .imessage)
        #expect(f.proactiveDone.map(\.id) == ["pro_1", "pro_2"])
        #expect(f.quietChecks.count == 6)
        #expect(f.upcoming.quietHours?.label == "22:00 – 08:00")
        #expect(f.upcoming.schedules.first?.title == "Nightly build")
        #expect(f.upcoming.loops.first?.title == "Renew passport")
        #expect(f.upcoming.morningBriefingAt == nil)
    }

    @Test func settingsRoundTripAndDefaults() throws {
        let empty = try JSONDecoder().decode(BotProactiveSettings.self, from: Data("{}".utf8))
        #expect(empty == BotProactiveSettings())
        #expect(!empty.enabled && empty.heartbeatMinutes == 30 && empty.quietHours.label == "22:00 – 08:00")
        let json = #"{"enabled":true,"heartbeatMinutes":15,"quietHours":{"enabled":false,"start":"23:00","end":"07:00"},"sources":["mail_calendar","web","unknown_source"],"instructions":"Family first.","delivery":"telegram","briefings":{"morning":{"enabled":true,"time":"07:30"},"evening":{"enabled":false,"time":"18:00"}}}"#
        let s = try JSONDecoder().decode(BotProactiveSettings.self, from: Data(json.utf8))
        #expect(s.sources == [.mailCalendar, .web])
        #expect(s.delivery == .telegram)
        #expect(s.briefings.morning == BotBriefingSlot(enabled: true, time: "07:30"))
        let back = try JSONDecoder().decode(BotProactiveSettings.self, from: JSONEncoder().encode(s))
        #expect(back == s)
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any]
        #expect(wire?["sources"] as? [String] == ["mail_calendar", "web"])
    }

    @Test func templatesMatchTheDaemon() {
        let a = BotProactiveSettings.template(.assistant)
        #expect(a?.enabled == true && a?.sources == [.mailCalendar, .channels] && a?.briefings.morning.enabled == true)
        let o = BotProactiveSettings.template(.opsNight)
        #expect(o?.heartbeatMinutes == 15 && o?.sources == [.fondationThreads] && o?.quietHours.enabled == false)
        #expect(a?.quietHours.enabled == true)
        #expect(BotProactiveSettings.template(.appOperator) == nil)
        #expect(BotProactiveSettings.template(.empty) == nil)
    }

    // MARK: Text

    @Test func pillAndTiles() {
        let now = Date(timeIntervalSince1970: 1_765_890_000)
        var f = BotTodayFeed(botId: "b", proactive: .init(enabled: true, nextCheckAt: 1_765_890_720_000))
        #expect(BotProactiveText.pill(f, now: now) == "Proactive · next check in 12 min")
        f.proactive.nextCheckAt = 1_765_889_000_000
        #expect(BotProactiveText.nextCheck(f, now: now) == "checking now")
        f.proactive.quietNow = true
        f.proactive.nextCheckAt = 1_765_890_000_000 + 3 * 3_600_000
        #expect(BotProactiveText.nextCheck(f, now: now).hasPrefix("quiet until "))
        #expect(BotProactiveText.quietChecks(1) == "1 quiet check")
        #expect(BotProactiveText.quietChecks(6) == "6 quiet checks")
        #expect(BotProactiveText.followUps([]) == "None")
        let tomorrow = Int64(Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000)
        let loops = [BotLoop(id: "a", title: "x", dueAt: tomorrow), BotLoop(id: "b", title: "y", dueAt: tomorrow),
                     BotLoop(id: "c", title: "z")]
        #expect(BotProactiveText.followUps(loops) == "2 tomorrow")
        #expect(BotProactiveText.followUps([BotLoop(id: "c", title: "z")]) == "1 later")
    }

    @Test func foldsProactivePromptsAndNothingReplies() {
        #expect(BotProactiveText.isProactivePrompt("[Fondation heartbeat · 2026-12-16 14:30] This is a scheduled check"))
        #expect(BotProactiveText.isProactivePrompt("[Fondation morning briefing · 2026-12-16 08:00] ..."))
        #expect(!BotProactiveText.isProactivePrompt("Rename the files"))
        for quiet in ["NOTHING", " **NOTHING**\n", "Nothing.", "`NOTHING`"] { #expect(BotProactiveText.isNothing(quiet), "\(quiet)") }
        #expect(!BotProactiveText.isNothing("NOTHING urgent but the build failed"))
    }

    @Test func timelineFold() throws {
        func item(_ id: String, _ run: String, _ type: String, _ text: String) -> String {
            #"{"id":"\#(id)","thread_id":"t","run_id":"\#(run)","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"\#(type)","text":"\#(text)"}}"#
        }
        let json = "[" + [
            item("u1", "r1", "user_message", "Rename the files"),
            item("a1", "r1", "assistant_message", "Done."),
            item("u2", "r2", "user_message", "[Fondation heartbeat · 2026-12-16 14:30] check"),
            item("c2", "r2", "command_execution", "ls"),
            item("a2", "r2", "assistant_message", "NOTHING"),
            item("u3", "r3", "user_message", "[Fondation morning briefing · 2026-12-16 08:00] brief"),
            item("a3", "r3", "assistant_message", "3 meetings today."),
        ].joined(separator: ",") + "]"
        let items = try JSONDecoder().decode([TurnItem].self, from: Data(json.utf8))
        let folded = BotProactiveTimeline.fold(items)
        #expect(folded.items.map(\.id) == ["u1", "a1", "a3"])
        #expect(folded.proactiveIds == ["a3"])
        #expect(BotProactiveTimeline.fold(Array(items.prefix(2))).items.count == 2)
    }

    @Test func noticeDecision() throws {
        let after = try JSONDecoder().decode(BotTodayFeed.self, from: Self.feedJSON)
        var before = after
        before.done.removeAll { $0.id == "pro_1" }
        #expect(BotProactiveNotice.decide(before: before, after: after)
                == .message(title: "Proactive", body: "Ops finished the build. 2 flaky tests."))
        var quietBefore = after
        quietBefore.quietChecks.count = 5
        #expect(BotProactiveNotice.decide(before: quietBefore, after: after) == .quiet)
        #expect(BotProactiveNotice.decide(before: after, after: after) == .ordinary)
    }

    /// The notice is decided against what was accounted for, not the feed on screen: a Today
    /// refresh between the end of the turn and the decision does not turn a quiet check into an
    /// ordinary notice. Old items (more than 3 minutes) are never notified again.
    @Test func noticeAgainstBase() throws {
        let after = try JSONDecoder().decode(BotTodayFeed.self, from: Self.feedJSON)
        let justAfter = Date(timeIntervalSince1970: 1_765_880_060)
        var base = BotProactiveNotice.Base(feed: after)
        base.notified.remove("pro_1")
        #expect(BotProactiveNotice.decide(base: base, after: after, now: justAfter)
                == .message(title: "Proactive", body: "Ops finished the build. 2 flaky tests."))
        // Same item, an hour later: too old to notify.
        #expect(BotProactiveNotice.decide(base: base, after: after, now: justAfter.addingTimeInterval(3600)) == .ordinary)
        var quiet = BotProactiveNotice.Base(feed: after)
        quiet.quietCount = 5
        #expect(BotProactiveNotice.decide(base: quiet, after: after, now: justAfter) == .quiet)
        // A new day: the count starts again, the first quiet check is still quiet.
        var newDay = BotProactiveNotice.Base(feed: after)
        newDay.quietCount = 9
        newDay.quietSince = 1_765_700_000_000
        #expect(BotProactiveNotice.decide(base: newDay, after: after, now: justAfter) == .quiet)
        #expect(BotProactiveNotice.decide(base: .init(feed: after), after: after, now: justAfter) == .ordinary)
    }

    // MARK: Requests

    func store() throws -> (FondationStoreViewModel, URLSession) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("t0k3n\n".utf8).write(to: dir.appendingPathComponent("api-token"))
        let auth = LocalDaemonAuth()
        auth.setProvider { LocalDaemonRegistration(baseURL: Self.local, dataDirectory: dir) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ProactiveStub.self]
        return (FondationStoreViewModel(baseURL: Self.local, localAuth: auth), URLSession(configuration: cfg))
    }

    /// The notice of a finished home-thread turn, as the Mac and iOS notifiers shape it: the
    /// bot's own message notifies as "✦ <bot>", a quiet check is dropped, anything else is kept.
    @Test func shapesFinishedTurnNotices() async throws {
        let (s, session) = try store()
        s.bots = [try JSONDecoder().decode(Bot.self, from: Data(#"""
        {"id":"bot_a","name":"Scout","avatar":"S","persona":"p","engine":{"kind":"provider","providerInstanceId":"c","model":"m"},
         "mode":"auto","homeThreadId":"thr_a","status":"idle","createdAt":1,"updatedAt":1}
        """#.utf8))]
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func feed(done: String, quiet: Int) -> Data {
            Data("""
            {"botId":"bot_a","generatedAt":\(now),"proactive":{"enabled":true,"heartbeatMinutes":30,"quietNow":false},
             "needsYou":[],"done":[\(done)],"quietChecks":{"count":\(quiet),"since":\(quiet > 0 ? "\(now)" : "null")},"upcoming":{}}
            """.utf8)
        }
        let message = #"{"id":"pro_9","kind":"proactive","at":\#(now),"title":"Build failed","text":"✦ The nightly build failed on main.","inboxId":"i"}"#
        var current = feed(done: "", quiet: 0)
        ProactiveStub.reset { r in r.path == "/api/bots/bot_a/today" ? (200, current) : (404, Data()) }
        let p = BotProactiveStore()
        let finished = NoticeDraft(key: "finished:thr_a", category: .turnFinished, title: "thr", body: "Done", threadId: "thr_a")
        try await BotProactiveTransport.$session.withValue(session) {
            _ = await p.refresh("bot_a", store: s)
            current = feed(done: message, quiet: 0)
            let shaped = await p.shape(finished, bots: s.bots, store: s, delay: .zero)
            #expect(shaped?.title == "✦ Scout")
            #expect(shaped?.body == "The nightly build failed on main.")
            current = feed(done: message, quiet: 1)
            #expect(await p.shape(finished, bots: s.bots, store: s, delay: .zero) == nil)
            var other = finished
            other.threadId = "thr_other"
            #expect(await p.shape(other, bots: s.bots, store: s, delay: .zero) == other)
            let card = NoticeDraft(key: "attention:thr_a", category: .approval, title: "OK?", threadId: "thr_a")
            #expect(await p.shape(card, bots: s.bots, store: s, delay: .zero) == card)
        }
    }

    @Test func routesAndMethods() async throws {
        let (s, session) = try store()
        let settingsJSON = Data(#"{"enabled":true,"heartbeatMinutes":20}"#.utf8)
        ProactiveStub.reset { r in
            switch (r.method, r.path) {
            case ("GET", "/api/bots/bot_a/today"): return (200, Self.feedJSON)
            case (_, "/api/bots/bot_a/proactive"): return (200, settingsJSON)
            case ("POST", "/api/bots/bot_a/loops/loop_1/snooze"): return (200, Data(#"{"id":"loop_1","title":"x","status":"snoozed","createdAt":1}"#.utf8))
            case ("POST", "/api/bots/bot_a/memory/suggestions/sug_1/accept"): return (200, Data(#"{"etag":"\"abc\""}"#.utf8))
            case ("POST", "/api/bots/bot_a/memory/suggestions/sug_2/accept"): return (409, Data(#"{"error":"MEMORY.md changed since you opened it","code":"conflict"}"#.utf8))
            case ("POST", "/api/bots/bot_a/memory/suggestions/sug_1/dismiss"): return (204, Data())
            default: return (404, Data())
            }
        }
        try await BotProactiveTransport.$session.withValue(session) {
            let feed = await s.botToday("bot_a")
            #expect(feed?.needsYou.count == 3)
            let settings = await s.botProactiveSettings("bot_a")
            #expect(settings?.heartbeatMinutes == 20)
            let saved = await s.saveBotProactiveSettings("bot_a", BotProactiveSettings(enabled: true, heartbeatMinutes: 20))
            #expect((try? saved.get())?.heartbeatMinutes == 20)
            #expect(await s.botLoopAction("bot_a", loopId: "loop_1", .snooze(untilMs: 42)) == nil)
            #expect(await s.acceptMemorySuggestion("bot_a", suggestionId: "sug_1", ifMatch: "\"old\"") == .saved(etag: "\"abc\""))
            #expect(await s.acceptMemorySuggestion("bot_a", suggestionId: "sug_2") == .conflict)
            #expect(await s.dismissMemorySuggestion("bot_a", suggestionId: "sug_1"))
            #expect(await s.botLoopAction("bot_a", loopId: "loop_9", .done) != nil)
            _ = try #require(feed)
        }
        let sent = ProactiveStub.lock.withLock { ProactiveStub.requests }
        let put = try #require(sent.first { $0.method == "PUT" })
        #expect(put.authorization == "Bearer t0k3n")
        let body = try JSONSerialization.jsonObject(with: put.body) as? [String: Any]
        #expect(body?["heartbeatMinutes"] as? Int == 20)
        let snooze = try #require(sent.first { $0.path.hasSuffix("/snooze") })
        #expect((try JSONSerialization.jsonObject(with: snooze.body) as? [String: Any])?["until"] as? Int == 42)
    }
}

/// Own stub for this suite: suites run in parallel, and `ChannelStub`'s handler is shared state.
final class ProactiveStub: URLProtocol, @unchecked Sendable {
    typealias Sent = ChannelStub.Sent
    nonisolated(unsafe) static var handler: (Sent) -> (Int, Data) = { _ in (500, Data()) }
    nonisolated(unsafe) static var requests: [Sent] = []
    static let lock = NSLock()

    static func reset(_ handler: @escaping (Sent) -> (Int, Data)) {
        lock.withLock {
            self.handler = handler
            requests = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = Sent(method: request.httpMethod ?? "GET", host: request.url?.host ?? "", path: request.url?.path ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization"),
                        cachePolicy: request.cachePolicy, body: StubProtocol.body(of: request))
        let (code, data) = Self.lock.withLock {
            Self.requests.append(sent)
            return Self.handler(sent)
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite struct BotLocalDataStatusTests {
    @Test func decodesAndExplains() throws {
        let s = try JSONDecoder().decode(BotLocalDataStatus.self, from: Data(#"{"mail":"full_disk_access","calendar":"not_determined","reminders":"ok","helper":"ok"}"#.utf8))
        #expect(!s.allGranted && s.canAsk && s.needsSystemSettings)
        #expect(s.lines.map(\.label) == ["Mail", "Calendars", "Reminders"])
        #expect(s.lines[0].detail.contains("Full Disk Access"))
        #expect(s.lines[1].detail == "Not allowed yet")
        #expect(s.lines[2].ok)
        let away = try JSONDecoder().decode(BotLocalDataStatus.self, from: Data(#"{"helper":"unavailable"}"#.utf8))
        #expect(away.lines.count == 1 && !away.lines[0].ok)
        let all = BotLocalDataStatus(mail: "ok", calendar: "ok", reminders: "ok", helper: "ok")
        #expect(all.allGranted && !all.canAsk && !all.needsSystemSettings)
    }
}
