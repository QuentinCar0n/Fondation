// [ios-threads A] Apps/mobile McpAppFullscreenScreen.tsx : route plein écran d'une app MCP
// (environmentId, threadId, itemId). Sans l'un des trois paramètres, barre "App" avec fermeture
// "Exit full screen" et "This app cannot be shown." ; sinon l'app est résolue depuis l'appel d'outil
// enregistré du fil (un lien ne peut pas fournir une app que l'appel n'a pas produite).
#if os(iOS)
import SwiftUI

public struct MobileThreadAMcpAppRouteScreen: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let store: FondationStoreViewModel
    let environmentId: String
    let threadId: String
    let itemId: String
    let onClose: (() -> Void)?

    public init(store: FondationStoreViewModel, environmentId: String, threadId: String, itemId: String, onClose: (() -> Void)? = nil) {
        self.store = store
        self.environmentId = environmentId
        self.threadId = threadId
        self.itemId = itemId
        self.onClose = onClose
    }

    private var missingParams: Bool {
        [environmentId, threadId, itemId].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The stored tool call that produced the app, only from the thread the link names.
    private var item: TurnItem? {
        guard !missingParams, store.currentPage?.thread.id == threadId else { return nil }
        return store.currentPage?.items.first { $0.id == itemId && $0.kind.appHtml != nil }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(item.map { $0.kind.server ?? $0.kind.name ?? "App" } ?? "App")
                    .font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Spacer()
                Button { close() } label: {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .medium))
                        .accessibilityHidden(true)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Exit full screen"))
            }
            .padding(.horizontal, 12)
            if let item, let html = item.kind.appHtml {
                McpAppFrame(server: item.kind.server ?? item.kind.name ?? "MCP", html: html)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                Text("This app cannot be shown.")
                    .font(.system(size: 14))
                    .foregroundStyle(MThread.secondaryFg(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                Spacer()
            }
        }
        .background(scheme == .dark ? Color.black : Color.white)
        .navigationBarHidden(true)
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
}
#endif
