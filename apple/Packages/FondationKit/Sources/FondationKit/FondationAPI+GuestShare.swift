import Foundation
import Observation

// Guest links (T3 `guestShare.ts`, `GuestShareControls.tsx`, daemon `guest_share.rs`). The guest
// opens the link on the Fondation Connect relay; these calls are the owner's side: make or end a
// link, read its state, send or dismiss each guest message, and the Labs switch.

public struct GuestShareAttachment: Codable, Sendable, Equatable, Hashable {
    public let hashBlake3: String
    public let filename: String
    public let mime: String
    public let sizeBytes: UInt64
    enum CodingKeys: String, CodingKey {
        case hashBlake3 = "hash_blake3", filename, mime, sizeBytes = "size_bytes"
    }
}

public struct GuestShareMessage: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let text: String
    /// pending | sent | dismissed
    public let status: String
    public let createdAtMs: Int64
    public let attachments: [GuestShareAttachment]
    enum CodingKeys: String, CodingKey {
        case id, text, status, attachments, createdAtMs = "created_at_ms"
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        status = try c.decode(String.self, forKey: .status)
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        attachments = try c.decodeIfPresent([GuestShareAttachment].self, forKey: .attachments) ?? []
    }
}

public struct GuestShareState: Codable, Sendable, Equatable {
    public let id: String
    public let threadId: String
    public let createdAtMs: Int64
    public let expiresAtMs: Int64
    public let guestName: String?
    public let messages: [GuestShareMessage]
    enum CodingKeys: String, CodingKey {
        case id, messages, threadId = "thread_id", createdAtMs = "created_at_ms",
             expiresAtMs = "expires_at_ms", guestName = "guest_name"
    }

    public var pending: [GuestShareMessage] { messages.filter { $0.status == "pending" } }
    public func expired(now: Date = .now) -> Bool { Double(expiresAtMs) / 1000 <= now.timeIntervalSince1970 }

    /// T3 `GuestShareStatus`: "Guest link expired", "<name> is a guest", "Guest link active".
    public func statusLabel(now: Date = .now) -> String {
        if expired(now: now) { return "Guest link expired" }
        if let n = guestName { return "\(n) is a guest" }
        return "Guest link active"
    }

    /// T3 `formatGuestExpiry`: "{hours}h left", "{minutes}m left", "Expired".
    public func timeLeft(now: Date = .now) -> String {
        let left = Double(expiresAtMs) / 1000 - now.timeIntervalSince1970
        if left <= 0 { return "Expired" }
        let minutes = max(1, Int(left / 60))
        return minutes >= 60 ? "\(minutes / 60)h left" : "\(minutes)m left"
    }
}

public struct GuestShareCreated: Codable, Sendable, Equatable {
    public let url: String
    public let share: GuestShareState
}

public struct GuestShareSettings: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let connectLinked: Bool
    public let active: Int
    enum CodingKeys: String, CodingKey { case enabled, active, connectLinked = "connect_linked" }
}

public struct GuestShareError: Error, LocalizedError, Sendable {
    public let status: Int
    public let message: String
    public var errorDescription: String? { message }
}

extension FondationStoreViewModel {
    private func guestRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 20
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw GuestShareError(status: status, message: text.isEmpty ? "HTTP \(status)" : text)
        }
        return (status, data)
    }

    private func guestPath(_ threadId: String) -> String { "api/threads/\(threadId)/guest-share" }

    /// The thread's guest link, or nil.
    public func guestShare(threadId: String) async throws -> GuestShareState? {
        let (_, d) = try await guestRequest(guestPath(threadId))
        return try JSONDecoder().decode(GuestShareState?.self, from: d)
    }

    /// A new link (ends the previous one). The URL is shown once.
    public func createGuestShare(threadId: String) async throws -> GuestShareCreated {
        let (_, d) = try await guestRequest(guestPath(threadId), method: "POST")
        return try JSONDecoder().decode(GuestShareCreated.self, from: d)
    }

    /// "Stop sharing": the link and the guest's session end at once.
    public func stopGuestShare(threadId: String) async throws {
        _ = try await guestRequest(guestPath(threadId), method: "DELETE")
    }

    /// Sends a guest message to the agent (`send`) or dismisses it (`dismiss`).
    public func resolveGuestMessage(threadId: String, messageId: String, send: Bool) async throws {
        _ = try await guestRequest("\(guestPath(threadId))/messages/\(messageId)", method: "POST",
                                   body: ["decision": send ? "send" : "dismiss"])
    }

    public func guestShareSettings() async throws -> GuestShareSettings {
        let (_, d) = try await guestRequest("api/guest-shares/settings")
        return try JSONDecoder().decode(GuestShareSettings.self, from: d)
    }

    /// Labs > Guest links. Off ends every guest link.
    @discardableResult
    public func setGuestShareEnabled(_ on: Bool) async throws -> GuestShareSettings {
        let (_, d) = try await guestRequest("api/guest-shares/settings", method: "POST", body: ["enabled": on])
        return try JSONDecoder().decode(GuestShareSettings.self, from: d)
    }
}

/// Live guest state of the open thread: polled while the thread shows (every 3 s with a link,
/// every 15 s without), so the banner and the approval cards follow the guest.
@MainActor
@Observable
public final class GuestShareMonitor {
    public private(set) var share: GuestShareState?
    public private(set) var busy: Set<String> = []
    public var error: String?
    public private(set) var threadId: String?
    private var task: Task<Void, Never>?

    public init() {}

    public func watch(_ store: FondationStoreViewModel, threadId: String?) {
        guard threadId != self.threadId else { return }
        task?.cancel()
        self.threadId = threadId
        share = nil
        error = nil
        guard let threadId else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                let s = try? await store.guestShare(threadId: threadId)
                guard let self, !Task.isCancelled, self.threadId == threadId else { return }
                if self.share != s { self.share = s }
                try? await Task.sleep(for: .seconds(s == nil ? 15 : 3))
            }
        }
    }

    public func refresh(_ store: FondationStoreViewModel) async {
        guard let threadId else { return }
        share = try? await store.guestShare(threadId: threadId)
    }

    public func stop(_ store: FondationStoreViewModel) async {
        guard let threadId else { return }
        do {
            try await store.stopGuestShare(threadId: threadId)
            share = nil
        } catch {
            self.error = "Could not stop sharing"
        }
    }

    public func resolve(_ store: FondationStoreViewModel, _ message: GuestShareMessage, send: Bool) async {
        guard let threadId else { return }
        busy.insert(message.id)
        defer { busy.remove(message.id) }
        do {
            try await store.resolveGuestMessage(threadId: threadId, messageId: message.id, send: send)
        } catch {
            self.error = send ? "Could not send guest message" : "Could not dismiss guest message"
        }
        await refresh(store)
    }
}
