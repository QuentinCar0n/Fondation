import Foundation

// What an extension wants the user to see (daemon commit 02ebcb3a): the live DomainEvent
// `extension.notice` (sequence 0, never stored) and the pending approvals at
// `GET /api/extensions/approvals`. An extension belongs to no thread, so these are app notices
// (banner, bell, system notification: AppNotice.swift), not timeline cards.
//
// - `extension_tripped`: the extension was stopped after repeated crashes (information);
// - `approval_request`: an approval, answered with Allow / Not now through
//   `POST /api/extensions/{id}/approvals/{request_id}` {"approved": bool}; a 404 means the
//   request is gone (answered elsewhere, extension stopped): the notice shows it as expired;
// - `approval_resolved`: answered on another device, the notice goes.

/// The `extension.notice` event.
public struct ExtensionNoticeEvent: Decodable, Equatable, Sendable {
    public enum Source: String, Sendable { case extensionTripped = "extension_tripped", approvalRequest = "approval_request", approvalResolved = "approval_resolved" }

    public let extensionId: String
    public let source: String
    public let message: String
    public let requestId: String?
    public let detail: String?

    enum CodingKeys: String, CodingKey {
        case extensionId = "extension_id", source, message, requestId = "request_id", detail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        extensionId = try c.decode(String.self, forKey: .extensionId)
        source = try c.decode(String.self, forKey: .source)
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        requestId = try c.decodeIfPresent(String.self, forKey: .requestId)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
    }

    public var kind: Source? { Source(rawValue: source) }

    /// From the event dictionary of the stream (`type` and the fields side by side).
    public static func from(_ event: [String: Any]) -> ExtensionNoticeEvent? {
        guard JSONSerialization.isValidJSONObject(event),
              let data = try? JSONSerialization.data(withJSONObject: event) else { return nil }
        return try? JSONDecoder().decode(ExtensionNoticeEvent.self, from: data)
    }
}

/// One pending approval of `GET /api/extensions/approvals`.
public struct ExtensionApprovalItem: Decodable, Equatable, Sendable {
    public let requestId: String
    public let extensionId: String
    public let title: String
    public let detail: String?
    public let createdAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id", extensionId = "extension_id", title, detail, createdAtMs = "created_at_ms"
    }

    public init(requestId: String, extensionId: String, title: String, detail: String? = nil, createdAtMs: Int64 = 0) {
        self.requestId = requestId
        self.extensionId = extensionId
        self.title = title
        self.detail = detail
        self.createdAtMs = createdAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        extensionId = try c.decode(String.self, forKey: .extensionId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
    }

    struct ListDTO: Decodable { let approvals: [ExtensionApprovalItem] }

    public static func decodeList(_ data: Data) -> [ExtensionApprovalItem]? {
        (try? JSONDecoder().decode(ListDTO.self, from: data))?.approvals
    }
}

@MainActor
public final class ExtensionNotices {
    public static let shared = ExtensionNotices()

    /// The answer the daemon gave to an approval.
    public enum Answer: Equatable, Sendable { case done, expired, failed }

    /// Test seam: replaces the catalog store's `daemonData(for:)`.
    var send: ((URLRequest) async throws -> (Data, URLResponse))?
    /// Test seam: where notices go.
    var center: NoticeCenter { NoticeCenter.shared }
    /// Approval notices posted from the pending list, to withdraw those gone since.
    private var posted: Set<String> = []

    init() {}

    // MARK: Words

    nonisolated static func approvalNoticeId(_ requestId: String) -> String { "extension-approval:\(requestId)" }
    nonisolated static func trippedNoticeId(_ extensionId: String) -> String { "extension-tripped:\(extensionId)" }

    /// Allow / Not now: the one approval vocabulary (ApprovalVerbs.swift), on the notice's
    /// approve / deny ids so Recent says Approved / Denied.
    nonisolated static var approvalActions: [AppNoticeAction] {
        [AppNoticeAction(id: AppNoticeAction.deny.id, title: ApprovalVerb.notNow.title(), role: .destructive),
         AppNoticeAction(id: AppNoticeAction.approve.id, title: ApprovalVerb.allow.title(), role: .primary)]
    }

    /// The use of a saved password for an extension (#2): once, for the session, or not now.
    nonisolated static var secretActions: [AppNoticeAction] {
        [AppNoticeAction(id: AppNoticeAction.deny.id, title: ApprovalVerb.notNow.title(), role: .destructive),
         AppNoticeAction(id: ApprovalScope.session.decision, title: ApprovalVerb.allowSession.title()),
         AppNoticeAction(id: AppNoticeAction.approve.id, title: ApprovalVerb.allowOnce.title(), role: .primary)]
    }

    nonisolated static func approvalNotice(requestId: String, extensionName: String, title: String, detail: String?,
                                           createdAt: Date = Date()) -> AppNotice {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return AppNotice(id: approvalNoticeId(requestId), kind: .extensionApproval,
                         title: t.isEmpty ? "\(extensionName) needs your OK" : t,
                         body: detail ?? "", source: extensionName,
                         actions: SecretApprovalID.matches(requestId) ? secretActions : approvalActions, createdAt: createdAt)
    }

    nonisolated static func trippedNotice(extensionName: String, extensionId: String, message: String) -> AppNotice {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return AppNotice(id: trippedNoticeId(extensionId), kind: .extensionStopped,
                         title: "\(extensionName) stopped",
                         body: m.isEmpty ? "It stopped after crashing several times. Turn it on again in Settings > Extensions." : m,
                         source: extensionName, actions: [])
    }

    private func name(_ id: String) -> String { ExtensionCatalog.shared.info(id)?.name ?? id }

    // MARK: Events

    /// A live `extension.notice` event.
    public func apply(_ event: ExtensionNoticeEvent) {
        switch event.kind {
        case .extensionTripped:
            center.post(Self.trippedNotice(extensionName: name(event.extensionId), extensionId: event.extensionId, message: event.message))
        case .approvalRequest:
            guard let rid = event.requestId else { return }
            postApproval(ExtensionApprovalItem(requestId: rid, extensionId: event.extensionId, title: event.message, detail: event.detail))
        case .approvalResolved:
            guard let rid = event.requestId else { return }
            posted.remove(rid)
            center.withdraw(notice: Self.approvalNoticeId(rid))
        case nil:
            break
        }
    }

    private func postApproval(_ item: ExtensionApprovalItem) {
        posted.insert(item.requestId)
        let createdAt = item.createdAtMs > 0 ? Date(timeIntervalSince1970: Double(item.createdAtMs) / 1000) : Date()
        let notice = Self.approvalNotice(requestId: item.requestId, extensionName: name(item.extensionId),
                                         title: item.title, detail: item.detail, createdAt: createdAt)
        let ext = item.extensionId, rid = item.requestId
        center.post(notice) { [weak self] action in
            guard let self, let scope = Self.scope(action, requestId: rid) else { return false }
            switch await self.answer(extensionId: ext, requestId: rid, scope: scope) {
            case .done: return true
            case .expired:
                self.posted.remove(rid)
                self.center.withdraw(notice: Self.approvalNoticeId(rid), expired: true)
                return false
            case .failed: return false
            }
        }
    }

    // MARK: Transport

    private func perform(_ req: URLRequest) async -> (Int, Data) {
        do {
            let (data, resp): (Data, URLResponse)
            if let send {
                (data, resp) = try await send(req)
            } else if let api = ExtensionCatalog.shared.api {
                (data, resp) = try await api.daemonData(for: req)
            } else {
                return (0, Data())
            }
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            return (0, Data())
        }
    }

    private func url(_ path: String) -> URL? {
        if let api = ExtensionCatalog.shared.api, send == nil { return api.baseURL.appendingPathComponent(path) }
        return send != nil ? URL(string: "http://127.0.0.1")!.appendingPathComponent(path) : nil
    }

    nonisolated static func scope(_ action: String, requestId: String) -> ApprovalScope? {
        switch action {
        case AppNoticeAction.approve.id: .once
        case AppNoticeAction.deny.id: .decline
        case ApprovalScope.session.decision: SecretApprovalID.matches(requestId) ? .session : nil
        default: nil
        }
    }

    public func answer(extensionId: String, requestId: String, approved: Bool) async -> Answer {
        await answer(extensionId: extensionId, requestId: requestId, scope: approved ? .once : .decline)
    }

    /// `POST /api/extensions/{id}/approvals/{request_id}`: 200 done, 404 the request is gone.
    func answer(extensionId: String, requestId: String, scope: ApprovalScope) async -> Answer {
        guard let u = url("api/extensions/\(extensionId)/approvals/\(requestId)") else { return .failed }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = scope == .session ? ["decision": scope.decision] : ["approved": scope.approves]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let (code, _) = await perform(req)
        switch code {
        case 200..<300: return .done
        case 404: return .expired
        default: return .failed
        }
    }

    /// On launch and on every (re)connection: the approvals that wait now. Those posted before
    /// and gone since were answered elsewhere.
    public func reloadPending() async {
        guard let u = url("api/extensions/approvals") else { return }
        let (code, data) = await perform(URLRequest(url: u))
        // An older daemon has no such route: nothing to show.
        guard code == 200, let items = ExtensionApprovalItem.decodeList(data) else { return }
        let live = Set(items.map(\.requestId))
        for rid in posted.subtracting(live) { center.withdraw(notice: Self.approvalNoticeId(rid)) }
        posted = posted.intersection(live)
        for item in items { postApproval(item) }
    }
}
