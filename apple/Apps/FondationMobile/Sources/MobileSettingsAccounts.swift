import FondationKit
import SwiftUI

/// Settings > Providers > Accounts: the Claude and Codex accounts of the Mac, with their sign-in
/// state and usage. iPhone and iPad only rename and recolor; adding and signing in stay on the Mac.
struct MobileAccountsSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var editing: ProviderAccount?

    var body: some View {
        MSSection("Accounts", info: "Add accounts and sign in on your Mac.") {
            ForEach(Array(store.providerAccounts.enumerated()), id: \.element.id) { i, a in
                Button { editing = a } label: { row(a) }
                    .buttonStyle(.plain)
                    .overlay(alignment: .top) { if i > 0 { MSSeparator(icon: true) } }
                    .accessibilityIdentifier("fd.settings.accounts.row.\(a.id)")
                    .accessibilityValue(a.signedIn ? "signed_in" : "signed_out")
                    .accessibilityHint("Rename or change the color")
            }
        }
        .task { _ = try? await store.listProviderAccounts() }
        .sheet(item: $editing) { a in MobileAccountEditSheet(store: store, account: a) }
    }

    private func row(_ a: ProviderAccount) -> some View {
        HStack(spacing: MSMetrics.rowIconGap) {
            MobileProviderLogo(provider: a.provider == "codex" ? "codex" : "claude", size: 21)
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(Color(providerHex: a.color ?? "") ?? MStyle.muted).frame(width: 8, height: 8)
                }
                .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
            VStack(alignment: .leading, spacing: 2) {
                Text(a.isMain ? "\(a.label) · Main" : a.label).textFont(MSType.body).foregroundStyle(MStyle.fg).textLines(1, large: 3)
                Text(detail(a)).textFont(MSType.footnote).foregroundStyle(MStyle.muted).textLines(1, large: 3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").glyphFont(13, weight: .semibold).foregroundStyle(MStyle.muted)
        }
        .padding(.horizontal, MSMetrics.hig.hPad).padding(.vertical, 6)
        .frame(minHeight: MSMetrics.hig.minRowDescribed)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func detail(_ a: ProviderAccount) -> String {
        var parts: [String] = []
        if a.provider != "replay" { parts.append(a.signedIn ? "Signed in" : "Not signed in") }
        if a.isLimited(at: Date()), let ms = a.limitedUntilMs {
            parts.append("Limited until \(Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .omitted, time: .shortened))")
        } else if let used = a.usage.compactMap(\.usedPercent).max() {
            parts.append("\(Int(used.rounded()))% used")
        }
        return parts.isEmpty ? (a.provider == "codex" ? "Codex" : "Claude") : parts.joined(separator: " · ")
    }
}

/// Rename and recolor one account.
private struct MobileAccountEditSheet: View {
    @Bindable var store: FondationStoreViewModel
    let account: ProviderAccount
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color = ""
    @State private var failed: String?

    var body: some View {
        NavigationStack {
            MSPage(spacing: 21) {
                MSSection {
                    TextField("Name", text: $name).textInputAutocapitalization(.words).autocorrectionDisabled()
                        .padding(.horizontal, 16).padding(.vertical, 11)
                        .accessibilityLabel("Account name")
                }
                MSSection("Color") {
                    HStack(spacing: 10) {
                        ForEach(ProviderAccountColors.palette, id: \.self) { hex in
                            Button { color = hex } label: {
                                Circle().fill(Color(providerHex: hex) ?? .gray).frame(width: 28, height: 28)
                                    .overlay(Circle().strokeBorder(MStyle.fg.opacity(color == hex ? 0.8 : 0), lineWidth: 2.5))
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(ProviderAccountColors.name(hex))
                            .accessibilityAddTraits(color == hex ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
            .navigationTitle(account.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .alert(failed ?? "", isPresented: Binding(get: { failed != nil }, set: { if !$0 { failed = nil } })) {
                Button("OK", role: .cancel) {}
            }
        }
        .presentationDetents([.medium])
        .onAppear {
            name = account.label
            color = account.color ?? ProviderAccountColors.palette[0]
        }
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespaces)
        Task {
            do {
                try await store.updateProviderAccount(id: account.id, label: n == account.label ? nil : n,
                                                      color: color == account.color ? nil : color)
                dismiss()
            } catch { failed = error.localizedDescription }
        }
    }
}
