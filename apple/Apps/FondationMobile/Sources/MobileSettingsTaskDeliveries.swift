import SwiftUI
import FondationKit

// Livraisons d'une tâche webhook, lues dans le journal du daemon
// (`GET /api/schedules/{id}/deliveries`, module webhook_deliveries). Même contenu que sur Mac.

struct MobileWebhookDelivery: Decodable, Identifiable, Equatable {
    let id: String
    let receivedAt: String
    let method: String
    let outcome: String
    let signatureVerified: Bool
    var pendingWindow: Bool? = nil
    let missingFields: [String]
    let error: String?
    var query: String? = nil
    var headers: [String: String]? = nil
    var body: String? = nil
    var bodyTruncated: Bool? = nil
    var renderedPrompt: String? = nil

    var label: String {
        if outcome == "accepted" { return pendingWindow == true ? "Opened window" : "Ran" }
        let labels = ["dispatch_failed": "Run failed", "duplicate": "Duplicate", "coalesced": "Coalesced", "filtered": "Filtered",
                      "rejected_signature": "Bad signature", "disabled": "Task paused", "rate_limited": "Rate limited", "expired": "Too old"]
        return labels[outcome] ?? outcome.replacingOccurrences(of: "_", with: " ")
    }
    var date: Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: receivedAt) ?? ISO8601DateFormatter().date(from: receivedAt)
    }
}

@MainActor
enum MobileWebhookDeliveries {
    static func list(_ store: FondationStoreViewModel, _ taskId: String) async -> [MobileWebhookDelivery]? {
        struct R: Decodable { let deliveries: [MobileWebhookDelivery] }
        guard let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/schedules/\(taskId)/deliveries")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONDecoder().decode(R.self, from: d))?.deliveries
    }
    static func one(_ store: FondationStoreViewModel, _ taskId: String, _ id: String) async -> MobileWebhookDelivery? {
        struct R: Decodable { let delivery: MobileWebhookDelivery }
        guard let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/schedules/\(taskId)/deliveries/\(id)")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONDecoder().decode(R.self, from: d))?.delivery
    }
}

struct MobileSettingsTaskDeliveries: View {
    @Bindable var store: FondationStoreViewModel
    let task: ScheduledTask
    @State private var rows: [MobileWebhookDelivery]?
    @State private var failed = false

    var body: some View {
        MSPage {
            if failed && rows == nil {
                MSNote("Could not load deliveries.")
            } else if let rows {
                if rows.isEmpty {
                    MSNote("No requests yet.")
                } else {
                    MSSection {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { i, d in
                            if i > 0 { MSSeparator() }
                            NavigationLink { MobileSettingsDeliveryDetail(store: store, taskId: task.id, summary: d) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(d.label) · \(d.method)").textFont(MSType.body).foregroundStyle(MStyle.fg)
                                    Text([d.date.map { $0.formatted(.relative(presentation: .named)) }, d.error].compactMap { $0 }.joined(separator: " · "))
                                        .textFont(MSType.footnote).foregroundStyle(MStyle.muted).lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16).padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                MSNote("Loading deliveries…")
            }
        }
        .navigationTitle("Deliveries · \(task.title)")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        if let r = await MobileWebhookDeliveries.list(store, task.id) { rows = r; failed = false } else { failed = true }
    }
}

struct MobileSettingsDeliveryDetail: View {
    @Bindable var store: FondationStoreViewModel
    let taskId: String
    let summary: MobileWebhookDelivery
    @State private var d: MobileWebhookDelivery?

    var body: some View {
        MSPage {
            if let d {
                MSSection {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(d.label) · \(d.method)").textFont(MSType.body).foregroundStyle(MStyle.fg)
                        if d.signatureVerified { Text("Signature verified").textFont(MSType.footnote).foregroundStyle(MStyle.muted) }
                        // « filtered » et « coalesced » expliquent l'issue, ce ne sont pas des erreurs.
                        if let e = d.error { Text(e).textFont(MSType.footnote).foregroundStyle(["filtered", "coalesced"].contains(d.outcome) ? MStyle.muted : MStyle.danger) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                block(d.pendingWindow == true ? "Scheduled run" : "Prompt sent to the agent",
                      d.renderedPrompt ?? (d.pendingWindow == true ? "Run scheduled when the window closes; no run started yet." : "No run was started for this request."))
                if !d.missingFields.isEmpty { MSNote("Empty placeholders: \(d.missingFields.joined(separator: ", "))") }
                block("Headers", (d.headers ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n"))
                if let q = d.query, !q.isEmpty { block("Query", q) }
                block(d.bodyTruncated == true ? "Body (truncated)" : "Body", (d.body ?? "").isEmpty ? "(empty)" : d.body ?? "")
            } else {
                MSNote("Loading delivery…")
            }
        }
        .navigationTitle(summary.label)
        .navigationBarTitleDisplayMode(.inline)
        .task { d = await MobileWebhookDeliveries.one(store, taskId, summary.id) }
    }

    private func block(_ title: String, _ text: String) -> some View {
        MSSection(title) {
            Text(text).textFont(13, design: .monospaced).foregroundStyle(MStyle.fg).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
    }
}
