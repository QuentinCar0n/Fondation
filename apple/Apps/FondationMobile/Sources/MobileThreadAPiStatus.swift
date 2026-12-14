import FondationKit
import SwiftUI

// [threads-A] Statut d'extension Pi (T3 floating-working-control.tsx + ThreadDetailScreen.tsx:830) :
// « Pi · <texte> · <texte> » ; à côté de la pilule d'objectif c'est un bouton avec l'indice
// « Shows the full Pi status », seul (fil prêt, sans objectif) c'est le statut flottant avec un chevron.
// L'appui ouvre l'alerte « Pi » avec chaque statut séparé par une ligne vide.

struct MobileThreadAExtensionStatus: Decodable, Equatable {
    let key: String
    let text: String
}

@MainActor
@Observable
final class MobileThreadAPiStatusStore {
    static let shared = MobileThreadAPiStatusStore()
    var statuses: [String: [MobileThreadAExtensionStatus]] = [:]

    func refresh(_ store: FondationStoreViewModel, threadId: String) async {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/extension-statuses")
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let v = try? JSONDecoder().decode([MobileThreadAExtensionStatus].self, from: data) else { return }
        if statuses[threadId] != v { statuses[threadId] = v }
    }

    func label(_ threadId: String) -> String? {
        guard let s = statuses[threadId], !s.isEmpty else { return nil }
        return "Pi · " + s.map(\.text).joined(separator: " · ")
    }

    func showAlert(_ threadId: String) {
        MobileThreadPRLinks.alert("Pi", (statuses[threadId] ?? []).map(\.text).joined(separator: "\n\n"))
    }
}

/// Bouton « Pi · … » placé après l'objectif dans la pilule flottante.
struct MobileThreadAPiStatusButton: View {
    let threadId: String
    let label: String

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(T3M.muted.opacity(0.3)).frame(width: 1, height: 16)
            Button { MobileThreadAPiStatusStore.shared.showAlert(threadId) } label: {
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                    .padding(.horizontal, 12).frame(height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityHint("Shows the full Pi status")
        }
    }
}

/// Statut flottant seul (T3 FloatingStatusLabel kind "extension") : texte + chevron.down.
struct MobileThreadAPiStatusPill: View {
    let threadId: String
    let label: String

    var body: some View {
        Button { MobileThreadAPiStatusStore.shared.showAlert(threadId) } label: {
            HStack(spacing: 6) {
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10)).foregroundStyle(T3M.fg)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14).frame(height: 44)
            .background(.regularMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// [threads-A] T3 features/threads/ChatGptSharingStatus.tsx, shown in Thread settings above Options when
// the selected provider is signed in with a ChatGPT account (usesChatGptSharing: authenticated and
// auth.subscriptionSharing). Left: Codex mark + "Using ChatGPT plan" (button "ChatGPT token sharing is
// active"), which opens "ChatGPT sharing is on" with the account, the plan note and the speed note.
// Right: link "Manage usage" to CHATGPT_USAGE_URL (packages/shared/src/usageLimits.ts:120).
struct MobileThreadAChatGptSharing: View {
    var email: String?
    @State private var showInfo = false
    @Environment(\.openURL) private var openURL
    static let usageURL = URL(string: "https://chatgpt.com/#settings/Usage")!

    static func message(email: String?) -> String {
        [email,
         "Eligible usage uses your ChatGPT plan. Credit settings and limits are managed in ChatGPT.",
         "Fast and Ultrafast are unavailable with this ChatGPT connection. Use an existing Codex CLI login for speed options your account supports."]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "\n\n")
    }

    var body: some View {
        HStack(spacing: 12) {
            Button { showInfo = true } label: {
                HStack(spacing: 8) {
                    MobileProviderLogo(provider: "codex", size: 14)
                    Text("Using ChatGPT plan").font(.system(size: 12)).foregroundStyle(T3M.muted)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("ChatGPT token sharing is active"))
            Spacer(minLength: 0)
            Button { openURL(Self.usageURL) } label: {
                Text("Manage usage").font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.primary)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isLink)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .alert("ChatGPT sharing is on", isPresented: $showInfo) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(Self.message(email: email))
        }
    }
}
