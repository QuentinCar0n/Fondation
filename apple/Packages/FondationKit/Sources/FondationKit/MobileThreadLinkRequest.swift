#if os(iOS)
import SwiftUI

// [ios-threads] Carte iOS `LinkRequestCard` (apps/mobile/src/features/threads/LinkRequestCard.tsx) :
// - en attente : "Link a machine to this environment" (ou "Link <host> to this environment"), raison de l'agent,
//   bouton plein "Choose machine…" / "Review link…", petit "Decline" à droite ;
//   connexion en lecture seule : "Only a session that manages access here can answer this." ;
// - répondue : ligne icône + "Linked a machine" / "Linked <host>" / "Declined" ;
// - feuille "Link a machine" / "Link <host>" : texte d'explication, "Check this address", section "Machine"
//   (Linked / Not connected, "Another address…"), "Address", attente de la machine ("Could not connect to <name>.",
//   Reconnect, "Use a pairing code instead"), "Pairing code", "What agents here may do there", "Use this link" / "Link",
//   "Cancel", erreur "Could not answer the request. Try again.".

/// Connexion en lecture seule : la carte ne propose pas de répondre.
private struct TimelineReadOnlyKey: EnvironmentKey { static let defaultValue = false }
public extension EnvironmentValues {
    var timelineReadOnly: Bool {
        get { self[TimelineReadOnlyKey.self] }
        set { self[TimelineReadOnlyKey.self] = newValue }
    }
}

/// `linkDestination` : l'hôte d'une adresse, sinon l'adresse telle quelle.
func mobileLinkDestination(_ raw: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespaces)
    if let host = URL(string: t)?.host, !host.isEmpty { return host }
    return t
}

struct MobileLinkRequestCard: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @Environment(\.timelineReadOnly) private var readOnly
    @State private var open = false
    @State private var declining = false

    private var url: String? { item.kind.url.flatMap { $0.isEmpty ? nil : $0 } }
    private var target: String? { url.map(mobileLinkDestination) }

    var body: some View {
        if let ok = item.kind.approved {
            HStack(spacing: 8) {
                Image(systemName: ok ? "checkmark" : "minus")
                    .glyphFont(13)
                    .foregroundStyle(.secondary)
                Text(ok ? (target.map { "Linked \($0)" } ?? "Linked a machine") : "Declined")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 36)
            .padding(.horizontal, 4)
            .padding(.bottom, 12)
            .accessibilityElement(children: .combine)
        } else {
            pending
        }
    }

    private var pending: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(target.map { "Link \($0) to this environment" } ?? "Link a machine to this environment")
                    .font(.body.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                if let reason = item.kind.hint, !reason.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(reason).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if readOnly {
                Text("Only a session that manages access here can answer this.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Button { open = true } label: {
                    Text(url == nil ? "Choose machine…" : "Review link…")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .fAccentProminentButton(glass: false)
                .buttonBorderShape(.capsule)
                .disabled(declining)
                HStack {
                    Spacer()
                    Button {
                        declining = true
                        callbacks.onRequestAction(.link(requestId: item.kind.requestId ?? "", approved: false))
                    } label: {
                        Text("Decline").font(.caption).foregroundStyle(.secondary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .disabled(declining)
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemBackground)))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.primary.opacity(0.1)))
        .padding(.bottom, 12)
        .sheet(isPresented: $open) {
            MobileLinkRequestSheet(item: item, callbacks: callbacks) { open = false }
        }
    }
}

struct MobileLinkRequestSheet: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    let onClose: () -> Void
    @Environment(\.timelineMachines) private var envMachines
    @Environment(\.timelineStore) private var store
    @State private var peers: [TimelineMachine] = []
    @State private var choice: String?
    @State private var address = ""
    @State private var code = ""
    @State private var codeFor = ""
    @State private var manualFor: String?
    @State private var access: LinkAccessLevel = .supervised
    @State private var reconnecting = false
    @State private var error: String?

    private static let another = "__another__"
    /// Pairs liés lus sur le démon (Linked), puis les machines connues de l'app non liées (Not connected).
    private var machines: [TimelineMachine] {
        var seen = Set<String>()
        return (peers + envMachines).filter { seen.insert($0.label).inserted }
    }
    private var url: String? { item.kind.url.flatMap { $0.isEmpty ? nil : $0 } }
    private var pickMachine: Bool { url == nil }
    /// `linkRequestInitialMachine` : la seule machine liée si l'agent n'a rien précisé, sinon rien.
    private var selected: String? {
        if let choice { return choice }
        if url != nil { return Self.another }
        return machines.count == 1 ? machines[0].id : nil
    }
    private var machine: TimelineMachine? { machines.first { $0.id == selected } }
    private var useExisting: Bool { machine?.linked == true }
    private var needsAddress: Bool { selected == Self.another }
    private var targetName: String? {
        if let machine { return machine.label }
        return url.map(mobileLinkDestination)
    }
    @State private var infoNotes = PageInfoNotes()
    private var targetKey: String { "\(selected ?? "none")\n\(needsAddress ? address.trimmingCharacters(in: .whitespaces) : "")" }
    private var pairingCode: String { codeFor == targetKey ? code : "" }
    /// Machine connue mais non jointe : `LinkPairingWait` tant qu'on n'a pas choisi de coller un code.
    private var waiting: Bool { machine != nil && !useExisting && manualFor != targetKey }
    private var ready: Bool {
        guard selected != nil else { return false }
        if useExisting { return true }
        if needsAddress && address.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        return !pairingCode.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        PageNote("Agents here can then launch, message and wait on chats there. It appears under Authorized clients in that machine's Sharing & access, where it can be revoked.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if let url, machine != nil {
                            Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if needsAddress && !useExisting && !address.trimmingCharacters(in: .whitespaces).isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Check this address").font(.subheadline.weight(.bold))
                            Text("This app cannot confirm it is one of your machines. The pairing code you paste is sent there.")
                                .font(.caption)
                            Text(mobileLinkDestination(address)).font(.caption).textSelection(.enabled)
                        }
                        .foregroundStyle(Color.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.12)))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.4)))
                        .accessibilityElement(children: .combine)
                    }
                    if pickMachine { machineSection }
                    if needsAddress && url == nil {
                        TextField("https://machine.tailnet.ts.net", text: $address)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Address")
                    }
                    if useExisting, let targetName {
                        PageNote("Existing link", "This environment is already linked to \(targetName). The agent can use that link as it is; change its access in Settings → Environments.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else if selected != nil {
                        if waiting, let machine {
                            pairingWait(machine)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("Paste the code", text: Binding(get: { pairingCode }, set: { code = $0; codeFor = targetKey }))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .textContentType(.oneTimeCode)
                                    .textFieldStyle(.roundedBorder)
                                    .accessibilityLabel("Pairing code")
                                Text(targetName.map { "Create a link on \($0): Settings → Sharing & access → Authorized clients → Create link, then paste its code here." }
                                     ?? "Create a link on a machine: Settings → Sharing & access → Authorized clients → Create link, then paste its code here.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        accessSection
                        PageNote("Access", "An agent here never gets more there than its own mode here either. Chats it starts there cannot change that environment's own chats, projects or settings.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error {
                        Text(error).font(.subheadline).foregroundStyle(.red)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    Button {
                        guard ready else { return }
                        callbacks.onRequestAction(.link(requestId: item.kind.requestId ?? "", approved: true))
                        onClose()
                    } label: {
                        Text(useExisting ? "Use this link" : "Link").font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .fAccentProminentButton(glass: false)
                    .buttonBorderShape(.capsule)
                    .disabled(!ready)
                    Button { onClose() } label: {
                        Text("Cancel").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
                .padding(20)
            }
            .pageInfoHost(infoNotes)
            .toolbar {
                if !infoNotes.notes.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) { PageInfoNotesButton(pageTitle: "About this page", notes: infoNotes) }
                }
            }
            .navigationTitle(pickMachine || targetName == nil ? "Link a machine" : "Link \(targetName!)")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.large])
        .task {
            if address.isEmpty, let url { address = url }
            guard let base = store?.baseURL,
                  let (d, _) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/peers")),
                  let list = try? JSONDecoder().decode([PeerLink].self, from: d) else { return }
            peers = list.map { TimelineMachine(id: $0.environmentId, label: $0.name, linked: true) }
        }
    }

    private var machineSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("MACHINE").font(.footnote).foregroundStyle(.secondary).padding(.leading, 16)
            VStack(spacing: 0) {
                ForEach(Array(machines.enumerated()), id: \.element.id) { idx, m in
                    if idx > 0 { Divider().padding(.leading, 16) }
                    choiceRow(id: m.id, icon: "desktopcomputer", title: m.label,
                              detail: m.linked ? "Linked" : "Not connected")
                }
                if !machines.isEmpty { Divider().padding(.leading, 16) }
                choiceRow(id: Self.another, icon: nil, title: "Another address…",
                          detail: "Link a machine this app does not know, by its https or Tailscale address.")
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        }
    }

    private func choiceRow(id: String, icon: String?, title: String, detail: String?) -> some View {
        Button {
            choice = id
            error = nil
        } label: {
            HStack(spacing: 12) {
                if let icon { Image(systemName: icon).foregroundStyle(.secondary) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body).foregroundStyle(.primary).lineLimit(1)
                    if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if selected == id {
                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(FStyle.accentAuto)
                }
            }
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected == id ? [.isButton, .isSelected] : .isButton)
    }

    private func pairingWait(_ m: TimelineMachine) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(reconnecting ? "Connecting to \(m.label)…" : "Could not connect to \(m.label).")
                    .font(.subheadline.weight(.bold))
                if !reconnecting {
                    Text("Reconnect, or paste a pairing code from \(m.label).").font(.caption)
                }
            }
            .foregroundStyle(reconnecting ? Color.primary : Color.orange)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(reconnecting ? Color.clear : Color.orange.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(reconnecting ? Color.primary.opacity(0.12) : Color.orange.opacity(0.4)))
            .accessibilityElement(children: .combine)
            if !reconnecting {
                Button {
                    reconnecting = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        reconnecting = false
                    }
                } label: {
                    Text("Reconnect").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
            }
            Button { manualFor = targetKey } label: {
                Text("Use a pairing code instead").font(.body).frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.plain)
            .foregroundStyle(FStyle.accentAuto)
        }
    }

    private var accessSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("WHAT AGENTS HERE MAY DO THERE").font(.footnote).foregroundStyle(.secondary).padding(.leading, 16)
            VStack(spacing: 0) {
                ForEach(Array(LinkAccessLevel.allCases.enumerated()), id: \.element.id) { idx, lvl in
                    if idx > 0 { Divider().padding(.leading, 16) }
                    Button { access = lvl } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(lvl.label).font(.body).foregroundStyle(.primary)
                                Text(lvl.detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if access == lvl {
                                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(FStyle.accentAuto)
                            }
                        }
                        .padding(16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(access == lvl ? [.isButton, .isSelected] : .isButton)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        }
    }
}
#endif
