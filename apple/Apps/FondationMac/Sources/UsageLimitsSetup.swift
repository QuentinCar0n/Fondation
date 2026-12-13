import FondationKit
import SwiftUI

// Bloc "Usage limits" de la carte environnement de T3 : ligne "Limits" avec le bouton "Set up"
// quand l'agent n'a pas l'accès à l'usage, puis le dialogue "Allow usage access to show this agent's limits."
// (mêmes descriptions par agent que T3). L'accès est la préférence par agent de Settings > Providers.

struct EnvUsageLimitsBlock: View {
    @Environment(\.colorScheme) private var scheme
    let providerId: String
    let onOpenUsage: () -> Void
    @State private var asking = false
    @State private var revision = 0

    private var hasAccess: Bool {
        _ = revision
        if ProcessInfo.processInfo.environment["FONDATION_USAGE_SETUP"] == "1" { return false }
        return UserDefaults.standard.object(forKey: Pref.providerUsageAccess(providerId)) as? Bool ?? true
    }

    /// Libellés T3 selon l'agent.
    static func accessDescription(_ providerId: String) -> String {
        let id = providerId.lowercased()
        if id.contains("claude") { return "Reads its session history, and its sign-in to match limits to your account and ask Anthropic for your reset credits." }
        if id.contains("gemini") || id.contains("antigravity") { return "Reads its conversation history, and its sign-in to ask Google for your limits." }
        if id.contains("opencode") { return "Reads its usage database, and its Go key to ask OpenCode for your Go limits." }
        return "Reads its sign-in to check limits."
    }

    var body: some View {
        VStack(spacing: 0) {
            EnvUsageBlock(title: "Usage limits", detail: hasAccess ? "No limits reported" : "Unavailable", fill: nil, onOpen: onOpenUsage)
            if !hasAccess {
                HStack {
                    Text("Limits").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                    Spacer()
                    Button { asking = true } label: {
                        Text("Set up").font(.system(size: 11, weight: .medium)).foregroundStyle(T3.controlFg(scheme))
                            .padding(.horizontal, 7).frame(height: 20)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(T3.fg(scheme).opacity(0.18), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Allow usage access to show this agent's limits.")
                }
                .padding(.horizontal, 10).frame(height: 24)
            }
        }
        .alert("Allow usage access to show this agent's limits.", isPresented: $asking) {
            Button("Allow") {
                UserDefaults.standard.set(true, forKey: Pref.providerUsageAccess(providerId))
                revision += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.accessDescription(providerId))
        }
    }
}
