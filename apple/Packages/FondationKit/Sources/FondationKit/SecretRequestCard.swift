import Observation
import SwiftUI

/// What the person typed on a secret card. It stays here until the daemon has taken it.
@MainActor @Observable
final class SecretAnswerDraft {
    var values: [String: String] = [:]
    private(set) var sending = false
    private(set) var failure: String?
    /// The answer given on this card, until the daemon sends `status`.
    private(set) var outcome: String?

    func save(_ requestId: String, with callbacks: TurnItemCallbacks) async {
        await send(.secretSave(requestId: requestId, values: values), outcome: "saved", failure: "Couldn't save. Try again.", callbacks)
    }

    func decline(_ requestId: String, with callbacks: TurnItemCallbacks) async {
        await send(.secretDecline(requestId: requestId), outcome: "declined", failure: "Couldn't decline. Try again.", callbacks)
    }

    /// The request is over: nothing typed stays in memory.
    func clear() {
        values = [:]
        failure = nil
    }

    private func send(_ action: TimelineRequestAction, outcome: String, failure words: String, _ callbacks: TurnItemCallbacks) async {
        guard !sending else { return }
        sending = true
        failure = nil
        defer { sending = false }
        // Without a caller that can report a failure, the answer is not known: nothing is given up.
        guard let checked = callbacks.onRequestActionChecked, await checked(action) == nil else {
            failure = words
            return
        }
        self.outcome = outcome
        values = [:]
    }
}

/// SecretRequestCard (apps/mobile/src/features/threads/SecretRequestCard.tsx,
/// packages/client-runtime/src/secretRequest.ts) : titre, raison, bouton "Open <host>" pour `url`,
/// un champ par valeur (`fields`, masqués sauf `secret: false`), "Save securely", note de
/// confidentialité selon `delivery`, "Decline". Statuts : "Saved securely and kept private",
/// "Declined", "Request ended". La valeur n'est jamais écrite dans la timeline ni gardée par l'app.
struct SecretRequestCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var draft = SecretAnswerDraft()
    @State private var revealed: Set<String> = []

    private var label: String { item.kind.label ?? "Secret" }
    private var fields: [SecretRequestFieldDTO] { item.kind.fields ?? [] }
    private var inputs: [(key: String, label: String, placeholder: String, secret: Bool)] {
        if fields.isEmpty { return [("", label, item.kind.placeholder ?? "Paste the secret", true)] }
        return fields.map { ($0.name, $0.label, $0.placeholder ?? "", $0.secret != false) }
    }
    private var status: String {
        if let s = item.kind.status, s != "pending" { return s }
        if item.kind.answered == true { return draft.outcome ?? "saved" }
        return "pending"
    }
    /// `secretRequestPrivacyNote`.
    private var privacyNote: String {
        if item.kind.delivery != "file" { return "Stored securely, never shown to the agent" }
        return fields.isEmpty
            ? "Kept out of chat, in a private file this agent's commands can read for 24 hours"
            : "Kept out of chat, in private files this agent's commands can read for 24 hours"
    }
    private var pageURL: URL? {
        guard let raw = item.kind.url, let u = URL(string: raw), ["http", "https"].contains(u.scheme ?? ""), u.host?.isEmpty == false else { return nil }
        return u
    }
    private var complete: Bool { inputs.allSatisfy { !(draft.values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(label).textFont(14, weight: .medium)
            if let r = item.kind.reason, !r.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(r).textFont(13).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if status != "pending" {
                HStack(spacing: 6) {
                    Image(systemName: status == "declined" ? "xmark" : (status == "cancelled" ? "clock" : "lock")).glyphFont(12)
                    Text(status == "declined" ? "Declined" : (status == "cancelled" ? "Request ended" : "Saved securely and kept private"))
                }
                .textFont(12)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("secretRequestStatus")
            } else if let reqId = item.kind.requestId {
                if let u = pageURL {
                    Button { openURL(u) } label: { Label("Open \(u.host ?? "")", systemImage: "arrow.up.right.square") }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("secretRequestOpenPage")
                }
                ForEach(inputs, id: \.key) { input in
                    VStack(alignment: .leading, spacing: 4) {
                        if !fields.isEmpty { Text(input.label).textFont(12).foregroundStyle(.secondary) }
                        HStack(spacing: 4) {
                            Group {
                                if !input.secret || revealed.contains(input.key) {
                                    TextField(input.placeholder, text: binding(input.key))
                                } else {
                                    SecureField(input.placeholder, text: binding(input.key))
                                }
                            }
                            .textFieldStyle(.plain)
                            .textFont(13, design: input.secret ? .monospaced : .default)
                            .autocorrectionDisabled()
                            .accessibilityLabel(fields.isEmpty ? label : input.label)
                            .accessibilityIdentifier("secretField_\(input.key.isEmpty ? "value" : input.key)")
                            .disabled(draft.sending)
                            .onSubmit { save(reqId) }
                            if input.secret {
                                Button {
                                    if revealed.contains(input.key) { revealed.remove(input.key) } else { revealed.insert(input.key) }
                                } label: {
                                    Image(systemName: revealed.contains(input.key) ? "eye.slash" : "eye").glyphFont(12).frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Show \(input.label)")
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(minHeight: 32)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
                    }
                }
                if let failure = draft.failure {
                    Text(failure).textFont(12).foregroundStyle(.red)
                        .accessibilityIdentifier("secretRequestFailure")
                }
                Button("Save securely") { save(reqId) }
                    .fAccentProminentButton(glass: false)
                    .disabled(draft.sending || !complete)
                    .accessibilityIdentifier("secretRequestSave")
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "lock").glyphFont(11)
                        Text(privacyNote)
                    }
                    .textFont(12)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Decline") { Task { await draft.decline(reqId, with: callbacks) } }
                        .buttonStyle(.plain)
                        .textFont(12)
                        .foregroundStyle(.secondary)
                        .disabled(draft.sending)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FondationPalette.surfaceCard(scheme))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onChange(of: status) { _, now in if now != "pending" { draft.clear() } }
        .onChange(of: draft.failure) { _, failure in
            if let failure { AccessibilityNotification.Announcement(failure).post() }
        }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { draft.values[key] ?? "" }, set: { draft.values[key] = $0 })
    }

    private func save(_ reqId: String) {
        guard complete else { return }
        Task { await draft.save(reqId, with: callbacks) }
    }
}
