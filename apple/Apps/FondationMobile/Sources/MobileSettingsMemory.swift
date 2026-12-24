import SwiftUI
import FondationKit

// Réglages > Customize > Memory (fonction Fondation, absente) : mémoire centrale (#15) en haut,
// puis sauvegarde des conversations dans
// un dépôt git privé et mémoire des agents. Même vue que le Mac (FondationKit/ConversationMemory.swift),
// en version compacte. Le démon fait la sauvegarde ; l'iPhone ne garde aucun jeton.
struct MobileMemorySettings: View {
    @Bindable var store: FondationStoreViewModel
    @State private var model = ConversationMemoryModel.shared
    @State private var central = CentralMemoryModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                CentralMemorySection(model: central, baseURL: store.baseURL, projects: store.shell?.projects ?? [], compact: true) {
                    NotificationCenter.default.post(name: .mobileB2PushThread, object: $0)
                }
                Text("Conversation backup").textFont(17, weight: .semibold).padding(.top, 12).padding(.horizontal, 4)
                ConversationMemorySettingsView(model: model, baseURL: store.baseURL, projects: store.shell?.projects ?? [], compact: true)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 40)
        }
        .msPageInfo()
        .scrollIndicators(.hidden)
        .background(MStyle.screen.ignoresSafeArea())
        .tint(MStyle.primary)
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.refresh(); await central.refresh() }
    }
}
