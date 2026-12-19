import SwiftUI
import FondationKit

// Réglages > Customize > Memory (fonction Fondation, absente de T3) : sauvegarde des conversations dans
// un dépôt git privé et mémoire des agents. Même vue que le Mac (FondationKit/ConversationMemory.swift),
// en version compacte. Le démon fait la sauvegarde ; l'iPhone ne garde aucun jeton.
struct MobileMemorySettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var model = ConversationMemoryModel.shared

    var body: some View {
        ScrollView {
            ConversationMemorySettingsView(model: model, baseURL: store.baseURL, projects: store.shell?.projects ?? [], compact: true)
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.refresh() }
    }
}
