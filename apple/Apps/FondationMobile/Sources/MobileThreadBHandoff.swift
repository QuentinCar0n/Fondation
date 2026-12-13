import FondationKit
import SwiftUI

// [threads-B] T3 thread-handoff-row.tsx: ThreadHandoffDivider. A provider change in a thread
// ("Context handoff", item `handoff`) and, at the end of the feed, the change the next send makes
// ("Context handoff pending", ThreadFeed.tsx footer). Each endpoint shows the provider mark and the
// model (or provider) label; tapping it shows the provider account (hint "Show provider account").

struct MobileThreadBHandoffEndpoint: Equatable {
    let instanceId: String
    let model: String?
}

struct MobileThreadBHandoffDivider: View {
    let store: FondationStoreViewModel
    let label: String
    let from: [MobileThreadBHandoffEndpoint]
    let to: MobileThreadBHandoffEndpoint
    var failed = false
    @State private var account: (title: String, detail: String)?

    var body: some View {
        let tint = failed ? T3.hex(0xE11D48) : T3M.muted
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Rectangle().fill(T3M.border).frame(height: 1)
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 11)).foregroundStyle(tint)
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(tint).fixedSize()
                Rectangle().fill(T3M.border).frame(height: 1)
            }
            HStack(spacing: 6) {
                ForEach(Array(from.enumerated()), id: \.offset) { i, e in
                    endpoint(e)
                    if i < from.count - 1 { Text(",").font(.system(size: 12)).foregroundStyle(T3M.muted).accessibilityHidden(true) }
                }
                if !from.isEmpty { Image(systemName: "arrow.right").font(.system(size: 11)).foregroundStyle(tint).accessibilityHidden(true) }
                endpoint(to)
            }
        }
        .padding(.vertical, 6)
        .alert(account?.title ?? "", isPresented: Binding(get: { account != nil }, set: { if !$0 { account = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(account?.detail ?? "")
        }
    }

    private func providerName(_ id: String) -> String {
        store.providers.first { $0.instanceId == id }?.label ?? id
    }

    private func endpointLabel(_ e: MobileThreadBHandoffEndpoint) -> String {
        if let m = e.model, !m.isEmpty {
            return store.providers.first { $0.instanceId == e.instanceId }?.models.first { $0.id == m }?.label ?? m
        }
        return providerName(e.instanceId)
    }

    private func endpoint(_ e: MobileThreadBHandoffEndpoint) -> some View {
        let label = endpointLabel(e)
        return Button { account = (label, providerName(e.instanceId)) } label: {
            HStack(spacing: 5) {
                MobileProviderLogo(provider: e.instanceId, size: 12)
                Text(label).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
            }
            .frame(minHeight: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint("Show provider account")
    }
}
