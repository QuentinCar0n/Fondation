import Foundation
import Observation

// Team routes of the bots (docs/bots/SPEC.md, P4; crates/fondation-bots/src/team.rs `team_router`):
//
//   GET /api/bots/{id}/team   200 {"reachable": [...]}; 404 not_found; 400 invalid_bot_id
//   PUT /api/bots/{id}/team   same answer, the stored list (unknown ids and duplicates dropped)
//   GET /api/bots/room        200 {"enabled": bool, "threadId": string|null, "members": [...]}
//   PUT /api/bots/room        body {"enabled", "members"}; the stored room (its thread created
//                             on the first activation)
//
// Both PUTs are guarded writes: they need the daemon's API token (`daemonData` sends it, one
// retry after a 401), or Fondation Connect from a paired iPhone. A refusal is the bots error
// JSON {"error", "code"}; the apps decide on `code` only.

/// Session the team requests go through instead of the store's (tests).
enum BotTeamTransport {
    @TaskLocal static var session: URLSession?
}

/// The bots one bot may message (`bot_list`, `bot_send`). Empty by default.
public struct BotTeamSettings: Codable, Equatable, Sendable {
    public var reachable: [String]

    public init(reachable: [String] = []) {
        self.reachable = reachable
    }
}

/// The shared, read-only team room: on or off, its thread once created, and its members.
public struct BotRoom: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// The room thread ("Team room" in the No project). Kept when the room is turned off, so
    /// turning it on again reuses it; nil before the first activation or once the thread is gone.
    public var threadId: String?
    public var members: [String]

    public init(enabled: Bool, threadId: String?, members: [String]) {
        self.enabled = enabled
        self.threadId = threadId
        self.members = members
    }

    /// Code of the daemon's 409 when a human writes in the room (`docs/bots/error-codes.json`).
    public static let readOnlyCode = "room_read_only"
    /// What the apps show for that refusal.
    public static let readOnlyMessage = "The team room is read-only. Write to a bot in its own thread."
    /// The read-only composer bar of the room thread, on Mac and iOS.
    public static let readOnlyBarText = "Team room: bots post their reports here. Write to a bot in its own thread."

    /// True when `threadId` is the room's thread. The daemon refuses human turns there even
    /// while the room is off, so `enabled` plays no part.
    public func isRoom(threadId: String?) -> Bool {
        guard let threadId, let own = self.threadId else { return false }
        return threadId == own
    }
}

/// The room as the apps last read it: drives the read-only composer bar of the room thread.
@MainActor
@Observable
public final class BotRoomState {
    public static let shared = BotRoomState()

    public var room: BotRoom?
    /// Daemon the room was read from: a failed read keeps the room only for the same daemon.
    @ObservationIgnored private var source: URL?
    /// Bumped by every room write this app applied: a read that started before it is older than
    /// the write's answer and is dropped.
    @ObservationIgnored private(set) var writes = 0
    /// Sequence of the reads started, and of the last one applied: an older read that answers
    /// after a newer one is dropped.
    @ObservationIgnored private(set) var reads = 0
    @ObservationIgnored private var lastAppliedRead = 0

    public init() {}

    /// Reads the room again (`GET /api/bots/room`). A daemon without the route (404) has no
    /// room; any other failure keeps the last room of the same daemon and forgets another's.
    public func refresh(_ store: FondationStoreViewModel) async {
        let base = store.baseURL
        let started = beginRead()
        let (code, data) = await store.botTeamRequest("api/bots/room")
        guard store.baseURL == base else { return }
        applyRead(code, data, from: base, startedAt: started)
    }

    /// Marks the start of a read: the write count and the read's sequence number.
    func beginRead() -> (writes: Int, read: Int) {
        reads &+= 1
        return (writes, reads)
    }

    /// The answer of a read started at `startedAt` (`beginRead`).
    func applyRead(_ code: Int, _ data: Data, from base: URL, startedAt: (writes: Int, read: Int)) {
        guard writes == startedAt.writes, startedAt.read > lastAppliedRead else { return }
        lastAppliedRead = startedAt.read
        if let room = FondationStoreViewModel.decodeRoom(code, data) {
            apply(room, from: base)
        } else if code == 404 || source != base {
            apply(nil, from: base)
        }
    }

    /// The room a write stored (`saveBotRoom`): newer than any read still in flight.
    func applyWrite(_ room: BotRoom, from base: URL) {
        writes &+= 1
        apply(room, from: base)
    }

    func apply(_ room: BotRoom?, from base: URL) {
        source = base
        if self.room != room { self.room = room }
    }
}

public extension BotsAPIError {
    /// What a team or room settings view shows for this refusal, chosen on the daemon's `code`.
    /// A refusal without a code (no answer, a proxy, an older daemon) gets a fixed text, so a
    /// body that is not the bots error JSON is never shown.
    var teamMessage: String {
        if status == 0 { return "Could not reach the Mac." }
        switch code {
        case "local_token_required"?: return NativeRefusal.localTokenRequired.message
        case "operate_required"?: return "This connection cannot change bots."
        case "not_found"?: return "This bot no longer exists."
        case BotRoom.readOnlyCode?: return BotRoom.readOnlyMessage
        case nil:
            return status == 404 ? "This Mac runs an older Fondation without bot teams. Update Fondation."
                : "The Mac refused the change (\(status))."
        default: return message
        }
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// `GET /api/bots/{id}/team`; nil on any failure.
    func botTeam(_ botId: String) async -> BotTeamSettings? {
        guard Self.isTeamBotId(botId) else { return nil }
        let (code, data) = await botTeamRequest("api/bots/\(botId)/team")
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotTeamSettings.self, from: data)
    }

    /// `PUT /api/bots/{id}/team`: the stored settings, nil on any failure.
    func setBotTeam(_ botId: String, _ s: BotTeamSettings) async -> BotTeamSettings? {
        try? await saveBotTeam(botId, s).get()
    }

    /// `setBotTeam` with the daemon's refusal (`code`, see `teamMessage`).
    func saveBotTeam(_ botId: String, _ s: BotTeamSettings) async -> Result<BotTeamSettings, BotsAPIError> {
        guard Self.isTeamBotId(botId) else {
            return .failure(BotsAPIError(status: 400, message: "Invalid bot id", code: "invalid_bot_id"))
        }
        guard let body = try? JSONEncoder().encode(s) else {
            return .failure(BotsAPIError(status: 0, message: "Could not encode the settings"))
        }
        let (code, data) = await botTeamRequest("api/bots/\(botId)/team", method: "PUT", body: body)
        guard (200..<300).contains(code) else { return .failure(Self.botsAPIError(code, data)) }
        guard let stored = try? JSONDecoder().decode(BotTeamSettings.self, from: data) else {
            return .failure(BotsAPIError(status: code, message: "Unexpected answer from the daemon"))
        }
        return .success(stored)
    }

    /// `GET /api/bots/room`; nil on any failure.
    func botRoom() async -> BotRoom? {
        let (code, data) = await botTeamRequest("api/bots/room")
        return Self.decodeRoom(code, data)
    }

    /// `PUT /api/bots/room`: the stored room, nil on any failure. Updates `BotRoomState.shared`.
    func setBotRoom(enabled: Bool, members: [String]) async -> BotRoom? {
        try? await saveBotRoom(enabled: enabled, members: members).get()
    }

    /// `setBotRoom` with the daemon's refusal (`code`, see `teamMessage`).
    func saveBotRoom(enabled: Bool, members: [String]) async -> Result<BotRoom, BotsAPIError> {
        let base = baseURL
        guard let body = try? JSONEncoder().encode(RoomBody(enabled: enabled, members: members)) else {
            return .failure(BotsAPIError(status: 0, message: "Could not encode the room"))
        }
        let (code, data) = await botTeamRequest("api/bots/room", method: "PUT", body: body)
        guard (200..<300).contains(code) else { return .failure(Self.botsAPIError(code, data)) }
        guard let room = Self.decodeRoom(code, data) else {
            return .failure(BotsAPIError(status: code, message: "Unexpected answer from the daemon"))
        }
        if baseURL == base { BotRoomState.shared.applyWrite(room, from: base) }
        return .success(room)
    }

    /// The room of a 2xx answer, else nil.
    nonisolated static func decodeRoom(_ code: Int, _ data: Data) -> BotRoom? {
        guard (200..<300).contains(code) else { return nil }
        return try? JSONDecoder().decode(BotRoom.self, from: data)
    }

    /// The daemon's bot id rule (`paths::valid_bot_id`): `bot_` then 1 to 64 ASCII letters,
    /// digits, `_` or `-`. Anything else never reaches a path.
    nonisolated static func isTeamBotId(_ id: String) -> Bool {
        guard id.hasPrefix("bot_") else { return false }
        let rest = id.utf8.dropFirst(4)
        return (1...64).contains(rest.count)
            && rest.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
            }
    }

    /// One request to the daemon with its local token; `(0, empty)` when it did not answer.
    internal func botTeamRequest(_ path: String, method: String = "GET", body: Data? = nil) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        guard let (data, resp) = try? await daemonData(for: req, via: BotTeamTransport.session),
              let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }
}

/// Body of `PUT /api/bots/room` (the daemon's `RoomBody`).
private struct RoomBody: Encodable {
    let enabled: Bool
    let members: [String]
}
