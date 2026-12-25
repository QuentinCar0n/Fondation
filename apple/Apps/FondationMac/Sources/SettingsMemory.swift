import FondationKit
import SwiftUI

// Réglages > Memory (fonction Fondation, absente) : mémoire centrale (#15, FondationKit/CentralMemoryView.swift)
// en haut, puis sauvegarde des conversations dans un
// dépôt git privé et mémoire des agents (serveur MCP `fondation-memory`). La vue est partagée avec
// iOS (FondationKit/ConversationMemory.swift) ; cette page ne fait que la poser dans le Mac.
struct MemorySettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var model = ConversationMemoryModel.shared
    @State private var central = CentralMemoryModel.shared

    var body: some View {
        // Pas de titre de page : la barre latérale nomme la page, comme pour les autres réglages.
        VStack(alignment: .leading, spacing: 16) {
            CentralMemorySection(model: central, baseURL: store.baseURL, projects: store.shell?.projects ?? []) {
                NotificationCenter.default.post(name: ScheduledSettingsPage.openThreadNotification, object: $0)
            }
            VStack(alignment: .leading, spacing: 0) {
                SPartTitle("Conversation backup")
                ConversationMemorySettingsView(model: model, baseURL: store.baseURL, projects: store.shell?.projects ?? [])
            }
        }
    }
}
