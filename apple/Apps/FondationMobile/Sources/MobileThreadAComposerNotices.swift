import FondationKit
import SwiftUI
import UIKit

// [ios-threads A] Notices au-dessus du composer, copiées apps/mobile :
// - ComposerFeedback.tsx : `/feedback [raison]` envoie un rapport au fournisseur du fil
//   ("Sending feedback to …", "Feedback sent to …" + "Thread ID: …", "Copy ID", "Dismiss feedback notice").
// - ComposerUsageLimits.tsx : `/usage-limits` ouvre le panneau des limites du fournisseur du fil
//   (comptes, fenêtres, "Dismiss usage limits" ; "Usage limits" quand aucun compte), ou l'alerte
//   "Usage limits unavailable" quand le fournisseur ne rapporte rien.
// Données : POST /api/threads/{id}/provider-feedback, GET /api/usage/limits.

struct MobileThreadAFeedbackSubmission: Identifiable, Equatable {
    enum Status: Equatable { case uploading, sent(String), failed(String) }
    let id = UUID()
    let command: String
    var vendor: String
    var status: Status

    var title: String {
        switch status {
        case .uploading: "Sending feedback to \(vendor)..."
        case .sent: "Feedback sent to \(vendor)"
        case .failed: "Could not send feedback to \(vendor)"
        }
    }
    var description: String? {
        switch status {
        case .uploading: nil
        case let .sent(id): "Chat ID: \(id)"
        case let .failed(msg): msg
        }
    }
}

struct MobileThreadAUsageReport: Equatable {
    let pool: MobileScreensLimitPool?
    let notices: [String]
}

@MainActor @Observable
final class MobileThreadAComposerState {
    static let shared = MobileThreadAComposerState()
    var feedback: [String: [MobileThreadAFeedbackSubmission]] = [:]
    var usage: [String: MobileThreadAUsageReport] = [:]
    var usageUnavailable = false

    /// Vendeur affiché : "OpenAI" pour Codex, sinon le nom du fournisseur.
    static func vendor(for providerId: String?, providers: [ProviderInstanceStatus]) -> String {
        let p = providers.first { $0.instanceId == providerId }
        if driver(for: providerId, providers: providers) == "codex" { return "OpenAI" }
        return p?.label.components(separatedBy: " (").first ?? "the provider"
    }

    /// Pilote du fournisseur du fil ; un fournisseur désactivé n'est plus listé : préfixe de son id.
    static func driver(for providerId: String?, providers: [ProviderInstanceStatus]) -> String? {
        if let p = providers.first(where: { $0.instanceId == providerId }) { return p.driverKind }
        return providerId?.split(separator: "-").first.map(String.init)
    }

    /// Called as the field empties. When it does not reach the provider, the command comes back to its draft,
    /// before what was typed since, with the audio of its dictations (#18).
    @discardableResult
    func sendFeedback(store: FondationStoreViewModel, threadId: String, command: String, reason: String) -> Task<Void, Never> {
        let vendor = Self.vendor(for: store.selectedThread?.providerInstanceId, providers: store.providers)
        var sub = MobileThreadAFeedbackSubmission(command: command, vendor: vendor, status: .uploading)
        feedback[threadId, default: []].append(sub)
        let id = sub.id
        let takes = DictationDraftTakes.shared.setAside(threadId)
        return Task { @MainActor in
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/provider-feedback"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["reason": reason])
            let result = try? await DaemonClient.shared.data(for: req)
            let code = (result?.1 as? HTTPURLResponse)?.statusCode ?? 0
            let body = result?.0 ?? Data()
            var sent = false
            if code == 200, let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let fid = j["feedback_id"] as? String {
                sub.vendor = (j["vendor"] as? String) ?? vendor
                sub.status = .sent(fid)
                sent = true
            } else {
                let msg = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                sub.status = .failed(msg.isEmpty ? "The request failed." : msg)
                MessageOutbox.shared.reject(threadId, RejectedMessage(text: command, reason: "")) // the notice says why
            }
            DictationDraftTakes.shared.settle(takes, delivered: sent, backTo: threadId)
            if let i = feedback[threadId]?.firstIndex(where: { $0.id == id }) { feedback[threadId]?[i] = sub }
        }
    }

    func dismissFeedback(threadId: String, id: UUID) { feedback[threadId]?.removeAll { $0.id == id } }

    private struct Report: Decodable { let pools: [MobileScreensLimitPool] }

    /// `openUsageLimits` : panneau si le fournisseur du fil rapporte des limites, sinon alerte.
    func openUsageLimits(store: FondationStoreViewModel, threadId: String) async {
        let driver = Self.driver(for: store.selectedThread?.providerInstanceId, providers: store.providers)
        guard let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/usage/limits")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let report = try? JSONDecoder().decode(Report.self, from: d),
              let pool = report.pools.first(where: { $0.driver == driver }) else {
            usage[threadId] = nil
            usageUnavailable = true
            return
        }
        usage[threadId] = MobileThreadAUsageReport(
            pool: pool.accounts.isEmpty ? nil : pool,
            notices: pool.accounts.isEmpty ? ["\(pool.label) has not reported limits yet."] : [])
    }
}

/// Pile des notices d'un fil, au-dessus du composer.
struct MobileThreadAComposerNotices: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    /// Mode d'accès du composer : la notice de politique gérée le corrige.
    var permission: Binding<String>? = nil
    @State private var state = MobileThreadAComposerState.shared

    var body: some View {
        VStack(spacing: 0) {
            if let permission {
                MobileThreadAManagedModeNotice(store: store, permission: permission)
            }
            ForEach(state.feedback[threadId] ?? []) { sub in
                MobileThreadAComposerFeedbackNotice(submission: sub) {
                    state.dismissFeedback(threadId: threadId, id: sub.id)
                }
            }
            if let report = state.usage[threadId] {
                MobileThreadAComposerUsageLimits(report: report) { state.usage[threadId] = nil }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(MobileMotion.snappy, value: state.usage[threadId])
        .task(id: threadId) { await MobileThreadAManagedLimits.shared.load(store) }
        .onChange(of: store.selectedThread?.runState) { _, _ in state.usage[threadId] = nil }
        .alert("Usage limits unavailable", isPresented: $state.usageUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This provider does not currently report limits.")
        }
    }
}

/// ComposerFeedback.tsx
struct MobileThreadAComposerFeedbackNotice: View {
    @Environment(\.colorScheme) private var scheme
    let submission: MobileThreadAFeedbackSubmission
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text(submission.title)
                    .textFont(14).foregroundStyle(FStyle.fg(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
                if submission.status != .uploading {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark").glyphFont(14).foregroundStyle(FStyle.fgMuted(scheme))
                            .frame(minWidth: 22, minHeight: 22)
                    }
                    .iconTouch(22)
                    .accessibilityLabel("Dismiss feedback notice")
                }
            }
            if let d = submission.description {
                Text(d).textFont(12).foregroundStyle(FStyle.fgMuted(scheme)).textSelection(.enabled)
            }
            if case let .sent(fid) = submission.status {
                Button {
                    MobileCopy.copy(fid)
                } label: {
                    Text("Copy ID").textFont(16, weight: .medium)
                        .foregroundStyle(MStyle.primary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy ID")
            }
        }
        .padding(16)
        .background(FStyle.cardBg(scheme), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
}

/// ComposerUsageLimits.tsx (AccountLimits dense).
struct MobileThreadAComposerUsageLimits: View {
    @Environment(\.colorScheme) private var scheme
    let report: MobileThreadAUsageReport
    let onClose: () -> Void

    private var close: some View {
        Button(action: onClose) {
            Image(systemName: "xmark").glyphFont(14).foregroundStyle(FStyle.fgMuted(scheme))
                .frame(minWidth: 22, minHeight: 22)
        }
        .iconTouch(22)
        .accessibilityLabel("Dismiss usage limits")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let pool = report.pool {
                    ForEach(Array(pool.accounts.enumerated()), id: \.element.id) { i, acc in
                        account(acc, pool: pool, first: i == 0)
                    }
                } else {
                    HStack(spacing: 12) {
                        Text("Usage limits").textFont(16).foregroundStyle(FStyle.fg(scheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        close
                    }
                    .padding(.horizontal, 16).padding(.top, 12)
                }
                ForEach(report.notices, id: \.self) { n in
                    Text(n).textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.horizontal, 16).padding(.vertical, 12)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 260)
        .fixedSize(horizontal: false, vertical: true)
        .background(FStyle.cardBg(scheme), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func account(_ acc: MobileScreensLimitAccount, pool: MobileScreensLimitPool, first: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle").glyphFont(14).foregroundStyle(FStyle.fg(scheme))
                Text(pool.label).textFont(15, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                if acc.label != pool.label {
                    Text("· \(acc.label)").textFont(13).foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1)
                }
                Spacer(minLength: 0)
                if first { close }
            }
            ForEach(acc.windows) { w in
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(w.label).textFont(14).foregroundStyle(FStyle.fg(scheme))
                            Spacer()
                            Text("\(w.remaining)% left").textFont(14).monospacedDigit().foregroundStyle(FStyle.fg(scheme))
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(FStyle.pill(scheme))
                                Capsule().fill(MStyle.emerald).frame(width: geo.size.width * CGFloat(w.remaining) / 100)
                            }
                        }
                        .frame(height: 6)
                        if let reset = w.resetLabel(now: ctx.date) {
                            Text(reset).textFont(12).monospacedDigit().foregroundStyle(FStyle.fgMuted(scheme))
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .overlay(alignment: .top) {
            if !first { Rectangle().fill(FStyle.border(scheme)).frame(height: 1) }
        }
    }
}


// MARK: - Politique gérée : plafond du mode d'accès

/// `ManagedRuntimeModeNotice` : tant que le mode du fil dépasse le plafond de la politique gérée
/// (`limits.maxRuntimeMode` de GET /api/managed-policy), « <org> limits threads to <mode>. Switch this
/// thread's mode to continue. » et « Switch to <mode> », qui règle le mode du prochain envoi.
@MainActor @Observable
final class MobileThreadAManagedLimits {
    static let shared = MobileThreadAManagedLimits()
    var organization: String?
    var ceiling: String?

    /// Ordre (approval-required < auto-accept-edits < auto < full-access), noms Fondation.
    static let order = ["supervised", "auto_accept_edits", "auto", "full_access"]
    static func normalize(_ raw: String) -> String {
        let m = raw.replacingOccurrences(of: "-", with: "_")
        return m == "approval_required" ? "supervised" : m
    }
    static func label(_ mode: String) -> String {
        switch mode {
        case "supervised": "Supervised"
        case "auto_accept_edits": "Auto-accept edits"
        case "full_access": "Full access"
        default: "Auto"
        }
    }

    func load(_ store: FondationStoreViewModel) async {
        guard let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/managed-policy")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            organization = nil; ceiling = nil; return
        }
        organization = j["organization"] as? String
        let raw = (j["limits"] as? [String: Any])?["maxRuntimeMode"] as? String
        ceiling = raw.map(Self.normalize).flatMap { Self.order.contains($0) ? $0 : nil }
    }

    /// Mode visé quand `mode` dépasse le plafond, sinon nil.
    func target(for mode: String) -> String? {
        guard let ceiling, let ci = Self.order.firstIndex(of: ceiling),
              let mi = Self.order.firstIndex(of: Self.normalize(mode)), mi > ci else { return nil }
        return ceiling
    }
}

struct MobileThreadAManagedModeNotice: View {
    @Bindable var store: FondationStoreViewModel
    @Binding var permission: String
    @State private var limits = MobileThreadAManagedLimits.shared

    var body: some View {
        Group {
            if let target = limits.target(for: permission), let org = limits.organization {
                let label = MobileThreadAManagedLimits.label(target)
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(org) limits chats to \(label). Switch this chat's mode to continue.")
                        .font(.footnote)
                        .foregroundStyle(MStyle.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { permission = target } label: {
                        Text("Switch to \(label)").textFont(15, weight: .semibold).frame(maxWidth: .infinity).frame(minHeight: 44)
                    }
                    .fAccentProminentButton(glass: false)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
    }
}
