import FondationKit
import Foundation

/// T3 device approval toast: "A device wants to connect to <environment>",
/// "<device>. Approve only if it shows code <code>.", with Approve / Deny / Review.
/// The daemon files the request (`POST /api/pair/requests`) when "Require approval for new devices"
/// is on; this loop polls the pending list and shows one toast per request until it is decided
/// or expires (the toast timeout is the request's remaining time, like T3 `remainingMs`).
@MainActor
enum DeviceApprovalToasts {
    private struct Pending: Decodable {
        let id: String
        let device: String
        let verificationCode: String
        let remainingMs: Int64
        enum CodingKeys: String, CodingKey {
            case id, device
            case verificationCode = "verification_code"
            case remainingMs = "remaining_ms"
        }
    }
    private struct List: Decodable { let requests: [Pending] }

    /// request id -> toast id
    private static var shown: [String: UUID] = [:]

    static func run(store: FondationStoreViewModel) async {
        let every = Double(ProcessInfo.processInfo.environment["FONDATION_DEVICE_POLL_S"] ?? "") ?? 3
        // Long polled: the daemon answers when a request is filed or decided (LongPoll);
        // `every` is the pace against an older daemon.
        var watch: LongPoll?
        while !Task.isCancelled {
            let url = store.baseURL.appendingPathComponent("api/pair/requests")
            if watch?.url != url { watch = LongPoll(url, fallback: .seconds(every)) }
            guard let data = await watch?.next() else { return }
            apply(data, store: store)
        }
    }

    private static func environmentLabel(_ store: FondationStoreViewModel) -> String {
        store.shell?.environment.name ?? Host.current().localizedName ?? "this machine"
    }

    private static func apply(_ data: Data, store: FondationStoreViewModel) {
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { return }
        let live = Set(list.requests.map(\.id))
        // Decided elsewhere or expired: close the toast.
        for (rid, tid) in shown where !live.contains(rid) {
            ToastCenter.shared.dismiss(tid)
            shown[rid] = nil
        }
        for r in list.requests where shown[r.id] == nil || !ToastCenter.shared.contains(shown[r.id]) {
            if shown[r.id] != nil { continue } // closed by the person: do not show again
            let base = store.baseURL
            let tid = ToastCenter.shared.show(
                .info,
                "A device wants to connect to \(environmentLabel(store))",
                description: "\(r.device). Approve only if it shows code \(r.verificationCode).",
                action: .init(title: "Approve") { decide(base, r.id, approve: true) },
                secondary: .init(title: "Deny") { decide(base, r.id, approve: false) },
                duration: max(1, Double(r.remainingMs) / 1000))
            ToastCenter.shared.update(tid) { t in
                t.extra = [.init(title: "Review") {
                    NotificationCenter.default.post(name: .fondationCommand, object: "sharingSettings")
                }]
            }
            shown[r.id] = tid
        }
    }

    private static func decide(_ base: URL, _ id: String, approve: Bool) {
        Task { @MainActor in
            var req = URLRequest(url: base.appendingPathComponent("api/pair/requests/\(id)/\(approve ? "approve" : "deny")"))
            req.httpMethod = "POST"
            let ok = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
            if !ok {
                ToastCenter.shared.show(.error, approve ? "Could not approve the device" : "Could not deny the device")
            }
        }
    }
}
