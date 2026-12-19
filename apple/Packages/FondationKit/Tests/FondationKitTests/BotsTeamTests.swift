import Foundation
import Testing
@testable import FondationKit

/// Team and room API of the bots (P4). JSON is what the daemon sends: serde camelCase of
/// `TeamSettings` and `RoomSettings` (`crates/fondation-bots/src/team.rs`), as the e2e tests of
/// `crates/fondation-remote/tests/bots_team_e2e.rs` read it. Room thread ids are
/// `thr_` + a simple UUID v7 (`bots_team_host.rs`).
@MainActor
@Suite(.serialized)
struct BotsTeamTests {
    static let local = URL(string: "http://127.0.0.1:7480")!
    static let roomThread = "thr_019b2a6f3c1e7d40a8e2b5c9d0f1a2b3"

    // MARK: Models

    @Test func decodesRoom() throws {
        let r = try JSONDecoder().decode(BotRoom.self, from: Data(#"{"enabled":true,"threadId":"thr_1","members":["bot_a"]}"#.utf8))
        #expect(r.enabled && r.threadId == "thr_1" && r.members == ["bot_a"])
        #expect(r.isRoom(threadId: "thr_1") && !r.isRoom(threadId: nil) && !r.isRoom(threadId: "thr_2"))
    }

    /// A fresh store: `RoomSettings::default()` serialised, `threadId` sent as null.
    @Test func decodesRoomWithoutThread() throws {
        let r = try JSONDecoder().decode(BotRoom.self, from: Data(#"{"enabled":false,"threadId":null,"members":[]}"#.utf8))
        #expect(r == BotRoom(enabled: false, threadId: nil, members: []))
        #expect(!r.isRoom(threadId: nil))
        #expect(!r.isRoom(threadId: "thr_1"))
    }

    /// A room turned off keeps its thread: still the room, still read-only.
    @Test func roomOffKeepsItsThread() throws {
        let json = #"{"enabled":false,"threadId":"\#(Self.roomThread)","members":["bot_a","bot_b"]}"#
        let r = try JSONDecoder().decode(BotRoom.self, from: Data(json.utf8))
        #expect(!r.enabled)
        #expect(r.isRoom(threadId: Self.roomThread))
    }

    @Test func encodesTeamSettings() throws {
        let data = try JSONEncoder().encode(BotTeamSettings(reachable: ["bot_b", "bot_c"]))
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Array(obj.keys) == ["reachable"])
        #expect(obj["reachable"] as? [String] == ["bot_b", "bot_c"])
    }

    @Test func decodesTeamSettings() throws {
        let s = try JSONDecoder().decode(BotTeamSettings.self, from: Data(#"{"reachable":["bot_b","bot_c"]}"#.utf8))
        #expect(s == BotTeamSettings(reachable: ["bot_b", "bot_c"]))
        let empty = try JSONDecoder().decode(BotTeamSettings.self, from: Data(#"{"reachable":[]}"#.utf8))
        #expect(empty.reachable.isEmpty)
    }

    @Test func botIdRuleMatchesTheDaemon() {
        #expect(FondationStoreViewModel.isTeamBotId("bot_a"))
        #expect(FondationStoreViewModel.isTeamBotId("bot_A-9_z"))
        #expect(FondationStoreViewModel.isTeamBotId("bot_" + String(repeating: "x", count: 64)))
        #expect(!FondationStoreViewModel.isTeamBotId("bot_" + String(repeating: "x", count: 65)))
        #expect(!FondationStoreViewModel.isTeamBotId("bot_"))
        #expect(!FondationStoreViewModel.isTeamBotId("a"))
        #expect(!FondationStoreViewModel.isTeamBotId("bot_../x"))
        #expect(!FondationStoreViewModel.isTeamBotId("bot_é"))
    }

    // MARK: Requests

    func store() throws -> (FondationStoreViewModel, URLSession) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("t0k3n\n".utf8).write(to: dir.appendingPathComponent("api-token"))
        let auth = LocalDaemonAuth()
        let base = Self.local
        auth.setProvider { LocalDaemonRegistration(baseURL: base, dataDirectory: dir) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [TeamStub.self]
        return (FondationStoreViewModel(baseURL: base, localAuth: auth), URLSession(configuration: cfg))
    }

    @Test func readsTeam() async throws {
        let (s, session) = try store()
        TeamStub.reset { _ in (200, Data(#"{"reachable":["bot_b"]}"#.utf8)) }
        let team = await BotTeamTransport.$session.withValue(session) { await s.botTeam("bot_a") }
        #expect(team == BotTeamSettings(reachable: ["bot_b"]))
        let sent = try #require(TeamStub.requests.first)
        #expect(sent.method == "GET")
        #expect(sent.path == "/api/bots/bot_a/team")
        #expect(sent.authorization == "Bearer t0k3n")
    }

    /// The daemon answers the stored list (unknown ids and duplicates dropped): that is what
    /// comes back, not what was sent.
    @Test func savesTeamWithTheTokenAndReturnsTheStoredList() async throws {
        let (s, session) = try store()
        TeamStub.reset { _ in (200, Data(#"{"reachable":["bot_b","bot_c"]}"#.utf8)) }
        let wanted = BotTeamSettings(reachable: ["bot_b", "bot_a", "bot_unknown", "bot_b", "bot_c"])
        let stored = await BotTeamTransport.$session.withValue(session) { await s.setBotTeam("bot_a", wanted) }
        #expect(stored == BotTeamSettings(reachable: ["bot_b", "bot_c"]))
        let sent = try #require(TeamStub.requests.first)
        #expect(TeamStub.requests.count == 1)
        #expect(sent.method == "PUT")
        #expect(sent.path == "/api/bots/bot_a/team")
        #expect(sent.authorization == "Bearer t0k3n")
        #expect(sent.contentType == "application/json")
        #expect(sent.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        let body = try JSONSerialization.jsonObject(with: sent.body) as? [String: [String]]
        #expect(body == ["reachable": wanted.reachable])
    }

    @Test func invalidBotIdNeverReachesThePath() async throws {
        let (s, session) = try store()
        TeamStub.reset { _ in (200, Data(#"{"reachable":[]}"#.utf8)) }
        let read = await BotTeamTransport.$session.withValue(session) { await s.botTeam("../room") }
        let saved = await BotTeamTransport.$session.withValue(session) { await s.saveBotTeam("bot_a/x", BotTeamSettings()) }
        #expect(read == nil)
        #expect(throws: BotsAPIError.self) { try saved.get() }
        if case .failure(let e) = saved { #expect(e.code == "invalid_bot_id") }
        #expect(TeamStub.requests.isEmpty)
    }

    @Test func savesRoomAndUpdatesTheSharedState() async throws {
        let (s, session) = try store()
        let answer = #"{"enabled":true,"threadId":"\#(Self.roomThread)","members":["bot_a"]}"#
        TeamStub.reset { _ in (200, Data(answer.utf8)) }
        BotRoomState.shared.room = nil
        let room = await BotTeamTransport.$session.withValue(session) {
            await s.setBotRoom(enabled: true, members: ["bot_a", "bot_unknown"])
        }
        #expect(room == BotRoom(enabled: true, threadId: Self.roomThread, members: ["bot_a"]))
        #expect(BotRoomState.shared.room == room)
        let sent = try #require(TeamStub.requests.first)
        #expect(sent.method == "PUT")
        #expect(sent.path == "/api/bots/room")
        #expect(sent.authorization == "Bearer t0k3n")
        let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(Set(body.keys) == ["enabled", "members"])
        #expect(body["enabled"] as? Bool == true)
        #expect(body["members"] as? [String] == ["bot_a", "bot_unknown"])
        BotRoomState.shared.room = nil
    }

    @Test func readsRoom() async throws {
        let (s, session) = try store()
        TeamStub.reset { _ in (200, Data(#"{"enabled":false,"threadId":null,"members":[]}"#.utf8)) }
        let room = await BotTeamTransport.$session.withValue(session) { await s.botRoom() }
        #expect(room == BotRoom(enabled: false, threadId: nil, members: []))
        #expect(TeamStub.requests.first?.path == "/api/bots/room")
    }

    // MARK: Refusals

    /// The daemon's code decides; its text only shows for codes the apps have no text of.
    @Test func refusalsDecideOnTheCode() async throws {
        let (s, session) = try store()
        let cases: [(Int, String, String?, String)] = [
            (401, #"{"error":"whatever text","code":"local_token_required"}"#, "local_token_required",
             NativeRefusal.localTokenRequired.message),
            (403, #"{"error":"whatever text","code":"operate_required"}"#, "operate_required",
             "This connection cannot change bots."),
            (404, #"{"error":"whatever text","code":"not_found"}"#, "not_found", "This bot no longer exists."),
            (400, #"{"error":"At most 256 bots","code":"bad_request"}"#, "bad_request", "At most 256 bots"),
            (500, #"{"error":"Internal error","code":"internal"}"#, "internal", "Internal error"),
            (404, "", nil, "This Mac runs an older Fondation without bot teams. Update Fondation."),
            (502, "<html>proxy echo of the request</html>", nil, "The Mac refused the change (502)."),
        ]
        for (status, body, code, text) in cases {
            TeamStub.reset { _ in (status, Data(body.utf8)) }
            let team = await BotTeamTransport.$session.withValue(session) { await s.saveBotTeam("bot_a", BotTeamSettings()) }
            let room = await BotTeamTransport.$session.withValue(session) { await s.saveBotRoom(enabled: true, members: []) }
            for result in [team.map { _ in () }, room.map { _ in () }] {
                guard case .failure(let e) = result else {
                    Issue.record("\(status) \(body) succeeded")
                    continue
                }
                #expect(e.status == status, "\(body)")
                #expect(e.code == code, "\(body)")
                #expect(e.teamMessage == text, "\(body)")
            }
        }
        #expect(BotsAPIError(status: 0, message: "Could not reach the daemon").teamMessage == "Could not reach the Mac.")
    }

    @Test func failedRoomWriteKeepsTheSharedState() async throws {
        let (s, session) = try store()
        let kept = BotRoom(enabled: true, threadId: Self.roomThread, members: ["bot_a"])
        BotRoomState.shared.room = kept
        TeamStub.reset { _ in (401, Data(#"{"error":"x","code":"local_token_required"}"#.utf8)) }
        let room = await BotTeamTransport.$session.withValue(session) { await s.setBotRoom(enabled: false, members: []) }
        #expect(room == nil)
        #expect(BotRoomState.shared.room == kept)
        BotRoomState.shared.room = nil
    }

    // MARK: Room state

    @Test func refreshFollowsTheDaemon() async throws {
        let (s, session) = try store()
        let state = BotRoomState()
        let on = #"{"enabled":true,"threadId":"\#(Self.roomThread)","members":["bot_a"]}"#
        TeamStub.reset { _ in (200, Data(on.utf8)) }
        await BotTeamTransport.$session.withValue(session) { await state.refresh(s) }
        #expect(state.room?.isRoom(threadId: Self.roomThread) == true)

        // A failed read (no answer, 500) keeps the room of the same daemon.
        TeamStub.reset { _ in (500, Data(#"{"error":"Internal error","code":"internal"}"#.utf8)) }
        await BotTeamTransport.$session.withValue(session) { await state.refresh(s) }
        #expect(state.room?.threadId == Self.roomThread)

        // A daemon without the route has no room.
        TeamStub.reset { _ in (404, Data()) }
        await BotTeamTransport.$session.withValue(session) { await state.refresh(s) }
        #expect(state.room == nil)
    }

    /// Task 5 M1: a read that started before a write and answers after it is older than the
    /// write's answer, and must not replace it (the first activation's room thread).
    @Test func readStartedBeforeAWriteIsDropped() {
        let state = BotRoomState()
        let base = Self.local
        let started = state.beginRead()
        let written = BotRoom(enabled: true, threadId: Self.roomThread, members: ["bot_a"])
        state.applyWrite(written, from: base)
        state.applyRead(200, Data(#"{"enabled":false,"threadId":null,"members":[]}"#.utf8), from: base, startedAt: started)
        #expect(state.room == written)
        // Nor does an older read's failure clear it.
        state.applyRead(404, Data(), from: base, startedAt: started)
        #expect(state.room == written)
        // A read started after the write applies.
        state.applyRead(200, Data(#"{"enabled":false,"threadId":"\#(Self.roomThread)","members":[]}"#.utf8), from: base, startedAt: state.beginRead())
        #expect(state.room == BotRoom(enabled: false, threadId: Self.roomThread, members: []))
    }

    /// Two reads in flight: the older one answering last does not replace the newer one.
    @Test func olderReadAnsweringLastIsDropped() {
        let state = BotRoomState()
        let base = Self.local
        let first = state.beginRead()
        let second = state.beginRead()
        let newer = #"{"enabled":true,"threadId":"\#(Self.roomThread)","members":["bot_a"]}"#
        state.applyRead(200, Data(newer.utf8), from: base, startedAt: second)
        state.applyRead(200, Data(#"{"enabled":false,"threadId":null,"members":[]}"#.utf8), from: base, startedAt: first)
        #expect(state.room == BotRoom(enabled: true, threadId: Self.roomThread, members: ["bot_a"]))
    }

    /// `saveBotRoom` itself marks its answer as a write: a GET sent before the PUT and answered
    /// after it leaves the written room in place.
    @Test func saveBotRoomWinsOverAnOlderRead() async throws {
        let (s, session) = try store()
        let old = #"{"enabled":false,"threadId":null,"members":[]}"#
        let new = #"{"enabled":true,"threadId":"\#(Self.roomThread)","members":["bot_a"]}"#
        TeamStub.reset { sent in sent.method == "GET" ? (200, Data(old.utf8)) : (200, Data(new.utf8)) }
        TeamStub.lock.withLock { TeamStub.delay = { $0.method == "GET" ? 0.5 : 0 } }
        BotRoomState.shared.room = nil
        await BotTeamTransport.$session.withValue(session) {
            let read = Task { await BotRoomState.shared.refresh(s) }
            // The GET goes out first, the PUT answers while it waits.
            while TeamStub.lock.withLock({ TeamStub.requests.isEmpty }) { try? await Task.sleep(for: .milliseconds(10)) }
            _ = await s.saveBotRoom(enabled: true, members: ["bot_a"])
            #expect(BotRoomState.shared.room?.threadId == Self.roomThread)
            await read.value
        }
        #expect(TeamStub.lock.withLock { TeamStub.requests.map(\.method) } == ["GET", "PUT"])
        #expect(BotRoomState.shared.room == BotRoom(enabled: true, threadId: Self.roomThread, members: ["bot_a"]))
        BotRoomState.shared.room = nil
    }

    @Test func roomRefusalHasItsOwnText() {
        let e = BotsAPIError(status: 409, message: "whatever", code: "room_read_only")
        #expect(e.teamMessage == BotRoom.readOnlyMessage)
    }

    @Test func failedReadForgetsAnotherDaemonsRoom() async throws {
        let (s, session) = try store()
        let state = BotRoomState()
        state.apply(BotRoom(enabled: true, threadId: Self.roomThread, members: []), from: URL(string: "http://127.0.0.1:9999")!)
        TeamStub.reset { _ in (500, Data()) }
        await BotTeamTransport.$session.withValue(session) { await state.refresh(s) }
        #expect(state.room == nil)
    }
}

/// Stub of the team routes. Separate from the other stubs: suites run in parallel.
final class TeamStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (StubProtocol.Sent) -> (Int, Data) = { _ in (500, Data()) }
    nonisolated(unsafe) static var requests: [StubProtocol.Sent] = []
    /// Seconds before an answer is delivered (off the lock and the loading thread).
    nonisolated(unsafe) static var delay: (StubProtocol.Sent) -> Double = { _ in 0 }
    static let lock = NSLock()

    static func reset(_ handler: @escaping (StubProtocol.Sent) -> (Int, Data)) {
        lock.withLock {
            self.handler = handler
            requests = []
            delay = { _ in 0 }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = StubProtocol.Sent(method: request.httpMethod ?? "GET", path: request.url?.path ?? "",
                                     authorization: request.value(forHTTPHeaderField: "Authorization"),
                                     contentType: request.value(forHTTPHeaderField: "Content-Type"),
                                     cachePolicy: request.cachePolicy, body: StubProtocol.body(of: request))
        let (code, data, wait) = Self.lock.withLock {
            Self.requests.append(sent)
            let (code, data) = Self.handler(sent)
            return (code, data, Self.delay(sent))
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        let deliver: @Sendable () -> Void = {
            self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if wait > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + wait, execute: deliver) } else { deliver() }
    }

    override func stopLoading() {}
}
