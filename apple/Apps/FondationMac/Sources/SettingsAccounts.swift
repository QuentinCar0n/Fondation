import AppKit
import FondationKit
import SwiftUI

/// Settings > Accounts: several Claude and Codex accounts, what each shares with the main
/// folder, and what a thread does when its account reaches a usage limit.
struct AccountsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var loaded = false
    @State private var error: String?
    @State private var adding = false
    @State private var signIn: (account: ProviderAccount, command: String)?
    @State private var deleting: ProviderAccount?
    @State private var reshare: (account: ProviderAccount, shared: [String])?
    @State private var busy: Set<String> = []

    private var limitAction: Binding<String> { store.serverBinding(\.limitAction, fallback: "offer") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SSection("Accounts", info: "Each new thread runs on the account you pick in the composer.") {
                Button { adding = true } label: { Label("Add account", systemImage: "plus") }
                    .fAccentProminentButton(glass: false)
                    .controlSize(.small)
                    .accessibilityIdentifier("fd.settings.accounts.add")
            } content: {
                if store.providerAccounts.isEmpty {
                    SRow(loaded ? "No accounts" : "Loading accounts", error ?? "") { EmptyView() }
                }
                ForEach(store.providerAccounts) { a in row(a) }
            }
            SSection("Usage limits") {
                SRow("When an account reaches its limit", info: "Applies to threads you started. Bots wait for their own account.") {
                    SPicker(value: limitAction, options: [("offer", "Offer another account"), ("switch", "Switch automatically"), ("wait", "Wait")], segmented: false)
                        .accessibilityIdentifier("fd.settings.accounts.limitAction")
                        .accessibilityValue(limitAction.wrappedValue)
                }
            }
        }
        .task { await load() }
        .sheet(isPresented: $adding) {
            AddAccountSheet(onAdd: { provider, name, color in
                Task {
                    do {
                        try await store.createProviderAccount(provider: provider, label: name, color: color)
                        await store.refreshProviders()
                        adding = false
                    } catch { self.error = error.localizedDescription; adding = false }
                }
            }, onCancel: { adding = false })
        }
        .confirmationDialog("Sign in", isPresented: Binding(get: { signIn != nil }, set: { if !$0 { signIn = nil } }), titleVisibility: .hidden) {
            Button("Open Terminal") {
                if let c = signIn?.command { SettingsShell.runInTerminal(c) }
                signIn = nil
            }
            Button("Cancel", role: .cancel) { signIn = nil }
        } message: {
            Text("Opens Terminal and runs:\n\n\(signIn?.command ?? "")")
        }
        .confirmationDialog("Delete \(deleting?.label ?? "")? Its folder is removed. Threads keep their history.",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let a = deleting { Task { await run(a) { try await store.deleteProviderAccount(id: a.id) } } }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        }
        .confirmationDialog("Replace this account's copy with the shared one?",
                            isPresented: Binding(get: { reshare != nil }, set: { if !$0 { reshare = nil } }), titleVisibility: .visible) {
            Button("Replace") {
                if let r = reshare {
                    Task { await run(r.account) { try await store.updateProviderAccount(id: r.account.id, shared: r.shared, confirmReshare: true) } }
                }
                reshare = nil
            }
            Button("Cancel", role: .cancel) { reshare = nil }
        }
    }

    @ViewBuilder
    private func row(_ a: ProviderAccount) -> some View {
        SRow(a.label, detail(a)) {
            HStack(spacing: 8) {
                if !a.signedIn && a.provider != "replay" {
                    SButton("Sign in") {
                        Task {
                            do { signIn = (a, try await store.providerAccountLoginCommand(id: a.id)) }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                }
                if a.isManaged {
                    SButton("", systemImage: "trash", destructive: true) { deleting = a }
                        .accessibilityLabel("Delete \(a.label)")
                        .disabled(busy.contains(a.id))
                }
            }
        }
        .titleExtra { Circle().fill(Color(providerHex: a.color ?? "") ?? .secondary).frame(width: 8, height: 8) }
        .badge(a.isMain ? "Main" : nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.settings.accounts.row.\(a.id)")
        .accessibilityValue(a.signedIn ? "signed_in" : "signed_out")
        if a.isManaged {
            ForEach(ProviderAccountSharing.items, id: \.id) { item in
                SRow(item.label) {
                    SSwitch(isOn: Binding(get: { a.shared.contains(item.id) }, set: { on in toggle(a, item.id, on) }),
                            label: "\(a.label): \(item.label)")
                        .disabled(busy.contains(a.id))
                }
                .padding(.leading, 16)
            }
        }
        ForEach(a.problems, id: \.self) { p in
            SRow("Kept a file where a shared link was expected: \(p.path)") { EmptyView() }
                .padding(.leading, 16)
        }
    }

    private func detail(_ a: ProviderAccount) -> String {
        var parts = [a.provider == "codex" ? "Codex" : a.provider == "claude" ? "Claude" : "Replay"]
        if a.provider != "replay" { parts.append(a.signedIn ? "Signed in" : "Not signed in") }
        if let plan = a.plan, !plan.isEmpty { parts.append(plan) }
        if a.isLimited(at: Date()), let ms = a.limitedUntilMs {
            let t = Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .omitted, time: .shortened)
            parts.append("Limited until \(t)")
        }
        return parts.joined(separator: " · ")
    }

    private func toggle(_ a: ProviderAccount, _ item: String, _ on: Bool) {
        var shared = a.shared.filter { $0 != item }
        if on { shared.append(item) }
        Task {
            await run(a) {
                do { try await store.updateProviderAccount(id: a.id, shared: shared) }
                catch let e as ProviderAccountError where !e.needsConfirmation.isEmpty { reshare = (a, shared) }
            }
        }
    }

    private func run(_ a: ProviderAccount, _ work: () async throws -> Void) async {
        busy.insert(a.id)
        defer { busy.remove(a.id) }
        do { try await work(); error = nil } catch { self.error = error.localizedDescription }
    }

    private func load() async {
        do { _ = try await store.listProviderAccounts(check: true); error = nil }
        catch { self.error = error.localizedDescription }
        loaded = true
    }
}

/// Add account: provider, name and color. Sign in comes after, from the row.
private struct AddAccountSheet: View {
    @Environment(\.colorScheme) private var scheme
    let onAdd: (String, String, String) -> Void
    let onCancel: () -> Void
    @State private var provider = "claude"
    @State private var name = ""
    @State private var color = ProviderAccountColors.palette[0]

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add account").font(.system(size: 16, weight: .semibold))
            Picker("Provider", selection: $provider) {
                Text("Claude").tag("claude")
                Text("Codex").tag("codex")
            }
            .pickerStyle(.segmented)
            TextField("Name", text: $name, prompt: Text("Work"))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("fd.settings.accounts.name")
            HStack(spacing: 8) {
                Text("Color").foregroundStyle(SettingsColors.muted(scheme))
                ForEach(ProviderAccountColors.palette, id: \.self) { hex in
                    Button { color = hex } label: {
                        Circle().fill(Color(providerHex: hex) ?? .gray).frame(width: 20, height: 20)
                            .overlay(Circle().strokeBorder(.primary.opacity(color == hex ? 0.8 : 0), lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(ProviderAccountColors.name(hex))
                    .accessibilityAddTraits(color == hex ? .isSelected : [])
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Add account") { onAdd(provider, trimmed, color) }
                    .fAccentProminentButton(glass: false)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || trimmed.count > 64)
                    .accessibilityIdentifier("fd.settings.accounts.create")
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
