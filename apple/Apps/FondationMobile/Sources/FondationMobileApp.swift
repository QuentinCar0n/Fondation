import FondationKit
import SwiftUI

@main
struct FondationMobileApp: App {
    @State private var store = FondationStoreViewModel()

    var body: some Scene {
        WindowGroup {
            FondationMobileRootView(store: store)
                .task { store.startSync() }
        }
    }
}

struct FondationMobileRootView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var hostInput = "http://127.0.0.1:7433"
    @State private var promptText = ""

    var body: some View {
        TabView {
            NavigationStack {
                List {
                    if let shell = store.shell {
                        let pending = shell.activeThreads.filter { $0.pendingApprovals > 0 }
                        if !pending.isEmpty {
                            Section("Approbations en attente") {
                                ForEach(pending) { t in
                                    NavigationLink(value: t.id) {
                                        HStack {
                                            Image(systemName: "exclamationmark.circle.fill")
                                                .foregroundStyle(FondationPalette.terracotta)
                                            VStack(alignment: .leading) {
                                                Text(t.title).font(.headline)
                                                Text("\(t.pendingApprovals) action(s) en attente")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        Section("Flotte · \(shell.environment.name) (\(shell.environment.rssMegabytes))") {
                            ForEach(shell.activeThreads) { t in
                                NavigationLink(value: t.id) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(t.title).font(.body)
                                            Text(t.branch ?? "main")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if t.runState.isWorking {
                                            Text("Working")
                                                .font(.caption)
                                                .foregroundStyle(FondationPalette.workingBlue)
                                        } else {
                                            Text("+\(t.diffAdded)")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(FondationPalette.doneGreen)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        ContentUnavailableView(
                            "Connexion à fondationd",
                            systemImage: "network",
                            description: Text("Appairez votre Mac par QR code ou saisissez son adresse LAN.")
                        )
                    }
                }
                .navigationTitle("Fondation")
                .navigationDestination(for: String.self) { threadId in
                    mobileThreadView(threadId: threadId)
                }
            }
            .tabItem { Label("Threads", systemImage: "bubble.left.and.bubble.right") }

            NavigationStack {
                Form {
                    Section("Serveur fondationd (LAN / Tailscale)") {
                        TextField("http://mac-studio.local:7433", text: $hostInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Connecter") {
                            if let url = URL(string: hostInput) {
                                store.baseURL = url
                                Task { await store.refreshShell() }
                            }
                        }
                        .tint(FondationPalette.terracotta)
                    }
                    Section("État") {
                        LabeledContent("Connexion", value: store.isConnected ? "Connecté" : "Hors ligne")
                        if let env = store.shell?.environment {
                            LabeledContent("RAM serveur", value: env.rssMegabytes)
                        }
                    }
                }
                .navigationTitle("Appairage")
            }
            .tabItem { Label("Réglages", systemImage: "gear") }
        }
        .tint(FondationPalette.terracotta)
    }

    @ViewBuilder
    private func mobileThreadView(threadId: String) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let items = store.currentPage?.items {
                        ForEach(items) { item in
                            TurnItemRow(item: item) { reqId, approve in
                                Task { await store.respondApproval(requestId: reqId, approve: approve) }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(FondationPalette.contentBg(scheme))

            HStack(spacing: 8) {
                TextField("Répondre ou réorienter…", text: $promptText)
                    .textFieldStyle(.roundedBorder)
                Button {
                    let msg = promptText
                    promptText = ""
                    Task { await store.sendTurn(text: msg) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(FondationPalette.terracotta)
                }
                .disabled(promptText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(12)
        }
        .navigationTitle(store.currentPage?.thread.title ?? "Thread")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.loadThread(threadId) }
    }
}
