import FondationKit
import SwiftUI

/// Porte de premier chargement, comme FirstRunGate : tant que l'état du daemon n'est jamais
/// arrivé, "Still connecting" puis, en cas d'erreur, "Your saved settings could not be loaded."
/// avec Details, Retry (nouvelle tentative de synchro) et Reload (reconnexion complète).
struct FirstRunGate: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var visible = false
    @State private var showDetails = false

    var body: some View {
        ZStack {
            // Ancre toujours présente : sans elle, .task ne part pas tant que la porte est vide.
            Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            if visible && store.shell == nil {
                VStack(spacing: 14) {
                    if store.lastError == nil {
                        ProgressView().controlSize(.small)
                        Text("Still connecting").font(.system(size: 15, weight: .semibold)).foregroundStyle(FStyle.fg(scheme))
                    } else {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 22)).foregroundStyle(FStyle.textDim(scheme))
                        Text("Your saved settings could not be loaded.").font(.system(size: 15, weight: .semibold)).foregroundStyle(FStyle.fg(scheme))
                    }
                    Text(store.baseURL.absoluteString).font(.system(size: 12, design: .monospaced)).foregroundStyle(FStyle.textDim(scheme))
                    if showDetails, let e = store.lastError {
                        Text(e).font(.system(size: 12)).foregroundStyle(FStyle.textDim(scheme)).multilineTextAlignment(.center)
                            .textSelection(.enabled).frame(maxWidth: 420)
                    }
                    HStack(spacing: 8) {
                        if store.lastError != nil {
                            Button(showDetails ? "Hide details" : "Details") { showDetails.toggle() }
                        }
                        Button("Retry") { store.startSync() }
                        Button("Reload") { store.reconnect(to: store.baseURL) }.keyboardShortcut("r", modifiers: .command)
                    }
                    .controlSize(.regular)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(FStyle.canvas(scheme))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("First run")
            }
        }
        .task {
            // Comme, rien pendant les premières secondes d'un démarrage normal.
            try? await Task.sleep(for: .seconds(3))
            visible = true
        }
    }
}
