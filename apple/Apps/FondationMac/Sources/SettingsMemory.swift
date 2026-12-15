import FondationKit
import SwiftUI

// Réglages > Memory (fonction Fondation, absente de T3) : sauvegarde des conversations dans un
// dépôt git privé et mémoire des agents (serveur MCP `fondation-memory`). La vue est partagée avec
// iOS (FondationKit/ConversationMemory.swift) ; cette page ne fait que la poser dans le Mac.
struct MemorySettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var model = ConversationMemoryModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Memory").font(T3.heading(20, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                .padding(.horizontal, 4)
            ConversationMemorySettingsView(model: model, baseURL: store.baseURL, projects: store.shell?.projects ?? [])
        }
    }
}
