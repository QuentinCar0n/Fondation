import FondationKit
import SwiftUI

/// Account a thread runs on, shown in the thread header when its provider has more than one
/// account, or when the account was deleted.
struct ThreadAccountChip: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let instanceId: String

    var body: some View {
        if ProviderAccountLookup.showsBadge(instanceId: instanceId, accounts: store.providerAccounts, providers: store.providers) {
            let account = ProviderAccountLookup.account(instanceId: instanceId, in: store.providerAccounts)
            let label = account?.label ?? ProviderAccountLookup.label(instanceId: instanceId, providers: store.providers)
            HStack {
                Spacer()
                chip(account: account, label: label)
            }
        }
    }

    private func chip(account: ProviderAccount?, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(account?.color.flatMap { Color(providerHex: $0) } ?? FStyle.fgMuted(scheme)).frame(width: 6, height: 6)
            Text(label).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(FStyle.fgMuted(scheme))
        .padding(.horizontal, 8).frame(height: 20)
        .overlay(Capsule().strokeBorder(FStyle.fg(scheme).opacity(0.12)))
        .help("This thread runs on \(label)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Account: \(label)")
        .e2eMarker("fd.thread.account", value: instanceId)
    }
}
