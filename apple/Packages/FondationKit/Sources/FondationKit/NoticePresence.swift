import Foundation

// Cross-device presence for notifications (daemon `/api/notifications/*`, notice_presence.rs).
// Each app reports whether it is in the foreground and which thread it shows; it reads the other
// devices back so `NoticeCenter` can stay quiet while the user is on another device, and it
// clears its own notifications for a thread read elsewhere.

public struct NoticePresenceSnapshot: Decodable, Equatable, Sendable {
    public struct Device: Decodable, Equatable, Sendable {
        public let deviceId: String
        public let platform: String
        public let active: Bool
        public let viewingThreadId: String?
        public let atMs: Int64
        enum CodingKeys: String, CodingKey {
            case platform, active
            case deviceId = "device_id", viewingThreadId = "viewing_thread_id", atMs = "at_ms"
        }
    }

    public struct Read: Decodable, Equatable, Sendable {
        public let atMs: Int64
        public let deviceId: String?
        enum CodingKeys: String, CodingKey { case atMs = "at_ms", deviceId = "device_id" }
    }

    public let nowMs: Int64
    public let devices: [Device]
    public let reads: [String: Read]
    /// The machine pushes thread alerts to the registered phones (daemon `mobile_push.rs`).
    public let remotePush: Bool
    enum CodingKeys: String, CodingKey { case devices, reads, nowMs = "now_ms", remotePush = "remote_push" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nowMs = try c.decode(Int64.self, forKey: .nowMs)
        devices = try c.decode([Device].self, forKey: .devices)
        reads = try c.decode([String: Read].self, forKey: .reads)
        // Older daemons do not send it.
        remotePush = try c.decodeIfPresent(Bool.self, forKey: .remotePush) ?? false
    }

    /// Other devices of the user, as `NoticePeer`s.
    public func peers(excluding me: String) -> [NoticePeer] {
        devices.filter { $0.deviceId != me }
            .map { NoticePeer(deviceId: $0.deviceId, platform: $0.platform, active: $0.active, viewingThreadId: $0.viewingThreadId) }
    }

    /// Reads made by other devices, newer than `since`, as dates in this device's clock.
    public func remoteReads(excluding me: String, since: [String: Int64]) -> [(thread: String, atMs: Int64, at: Date)] {
        // The daemon clock may differ from ours: shift by the gap seen in `now_ms`.
        let skew = Date().timeIntervalSince1970 * 1000 - Double(nowMs)
        return reads.compactMap { thread, r in
            guard r.deviceId != me, r.atMs > (since[thread] ?? 0) else { return nil }
            return (thread, r.atMs, Date(timeIntervalSince1970: (Double(r.atMs) + skew) / 1000))
        }
    }
}

/// Talks to the daemon and feeds `NoticeCenter`.
@MainActor
public final class NoticePresenceSync {
    public static let shared = NoticePresenceSync()

    public let deviceId: String
    private var baseURL: () -> URL? = { nil }
    private var platform = "unknown"
    private var center: NoticeCenter = .shared
    private var loop: Task<Void, Never>?
    private var lastReport: (active: Bool, viewing: String?)?
    private var lastFetch: Date?
    /// Last word of the connected machine: it pushes thread alerts to the registered phones.
    public private(set) var remotePush = false
    /// Read marks already applied, by thread (daemon milliseconds).
    private var appliedReads: [String: Int64] = [:]

    private static let deviceKey = "fondation.notices.deviceId"

    public init(defaults: UserDefaults = .standard) {
        if let id = defaults.string(forKey: Self.deviceKey) {
            deviceId = id
        } else {
            let id = "dev-" + UUID().uuidString.lowercased().prefix(12)
            defaults.set(String(id), forKey: Self.deviceKey)
            deviceId = String(id)
        }
    }

    /// Starts the heartbeat. `baseURL` returns nil while not connected.
    public func start(platform: String, center: NoticeCenter = .shared, baseURL: @escaping () -> URL?) {
        self.platform = platform
        self.center = center
        self.baseURL = baseURL
        center.onLocalRead = { [weak self] thread in Task { await self?.postRead(thread) } }
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.report(force: true)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// Reports now when the app state or the open thread changed (scene phase, selection).
    public func report(force: Bool = false) async {
        guard let base = baseURL() else { return }
        let state = (active: center.appActive(), viewing: center.viewingThreadId())
        if !force, let l = lastReport, l.active == state.active, l.viewing == state.viewing { return }
        lastReport = state
        var req = URLRequest(url: base.appendingPathComponent("api/notifications/presence/\(deviceId)"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["platform": platform, "active": state.active]
        if let v = state.viewing { body["viewing_thread_id"] = v }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let snap = try? JSONDecoder().decode(NoticePresenceSnapshot.self, from: data) else { return }
        apply(snap)
    }

    /// Reads the other devices when the last read is older than `maxAge` (before a decision).
    public func refreshIfStale(maxAge: TimeInterval = 10) async {
        if let l = lastFetch, Date().timeIntervalSince(l) < maxAge { return }
        guard let base = baseURL() else { return }
        var req = URLRequest(url: base.appendingPathComponent("api/notifications/presence"))
        req.timeoutInterval = 3
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let snap = try? JSONDecoder().decode(NoticePresenceSnapshot.self, from: data) else { return }
        apply(snap)
    }

    private func apply(_ snap: NoticePresenceSnapshot) {
        lastFetch = Date()
        remotePush = snap.remotePush
        center.setPeers(snap.peers(excluding: deviceId))
        let reads = snap.remoteReads(excluding: deviceId, since: appliedReads)
        // Safe on the first snapshot too: a read older than a notice leaves that notice alone.
        for r in reads {
            appliedReads[r.thread] = r.atMs
            center.applyRemoteRead(r.thread, at: r.at)
        }
    }

    private func postRead(_ thread: String) async {
        guard let base = baseURL() else { return }
        var req = URLRequest(url: base.appendingPathComponent("api/notifications/read"))
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["thread_id": thread, "device_id": deviceId])
        _ = try? await DaemonClient.shared.data(for: req)
    }
}
