// Connexion d'un serveur MCP depuis le fil, copiée de l'app native T3 (apps/mobile) :
// - thread-work-log.tsx : la notice « sign-in » est une ligne du journal avec, à droite,
//   « Sign in » (couleur primaire), « Signed in » (vert) ou « Turned off » (atténué) ;
//   tant qu'elle n'est ni connectée ni coupée, un appui ouvre la feuille ;
// - McpSignInSheet.tsx : feuille « Sign in to <server> », texte d'aide, Open sign-in page
//   (démarre la connexion puis ouvre le navigateur), champ « Address of the page your browser
//   opened » (placeholder http://127.0.0.1:…/callback?code=…), erreur, Finish sign-in,
//   Turn off ou Don't ask again, Cancel.
// Le daemon garde les jetons (mcp_oauth.rs) : l'app n'envoie que le nom du serveur et l'adresse
// collée, et ne reçoit que l'adresse de la page d'autorisation et l'état « signed-in ».
// Le Mac garde sa carte T3 web (McpSignInCard, TimelineMcpCards.swift).
#if os(iOS)
import SwiftUI
import UIKit

struct MobileMcpSignInRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    let server: String
    let summary: String?
    /// Mêmes clés que la carte Mac : une connexion faite sur l'un se voit sur l'autre écran.
    @AppStorage("fondation.mcp.signin.muted") private var mutedRaw = ""
    @AppStorage("fondation.mcp.signin.done") private var doneRaw = ""
    @State private var open = false
    @State private var turnedOffHere = false

    init(item: TurnItem) {
        // message : "<serveur>\n<résumé>".
        let parts = (item.kind.message ?? "").components(separatedBy: "\n")
        server = parts.first ?? ""
        summary = parts.dropFirst().first
    }

    private var signedIn: Bool {
        store?.mcpSignIns[server]?.signIn == "signed-in" || doneRaw.split(separator: "\n").contains(Substring(server))
    }
    private var turnedOff: Bool {
        turnedOffHere || store?.mcpSignIns[server]?.unavailable == "turned-off"
            || store?.mcpServers.first(where: { $0.name == server })?.enabled == false
    }
    private var muted: Bool { mutedRaw.split(separator: "\n").contains(Substring(server)) }
    /// T3 : connectée ou coupée, la notice redevient une ligne ordinaire.
    private var opensSignIn: Bool { !signedIn && !turnedOff }
    private var label: String {
        if let summary, !summary.isEmpty { return summary }
        return "\(server) needs a sign-in"
    }

    var body: some View {
        if muted && opensSignIn {
            EmptyView()
        } else {
            Button {
                guard opensSignIn else { return }
                UISelectionFeedbackGenerator().selectionChanged()
                open = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 13))
                        .foregroundStyle(MT3.tertiaryFg(scheme))
                        .frame(width: 18)
                    Text(label)
                        .font(.system(size: 14))
                        .foregroundStyle(MT3.fg(scheme))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(signedIn ? "Signed in" : turnedOff ? "Turned off" : "Sign in")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(signedIn ? Color.green : turnedOff ? MT3.secondaryFg(scheme) : MT3.primaryText(scheme))
                        .padding(.trailing, 4)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!opensSignIn)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(opensSignIn ? "Sign in to \(server)" : signedIn ? "\(label), signed in" : "\(label), turned off") // T3 thread-work-log.tsx accessibilityLabel
            .accessibilityAddTraits(opensSignIn ? .isButton : [])
            // [ios-parity2] T3 : indice et copie de la ligne à l'appui long.
            .accessibilityHint(opensSignIn ? "Opens the sign-in. Long press to copy." : "Long press to copy.")
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                UIPasteboard.general.string = label
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            })
            // FONDATION_MCP_SIGNIN_OPEN=<serveur> : ouvre la feuille au démarrage (preuves, sans presser Sign in).
            .onAppear {
                let forced = ProcessInfo.processInfo.environment["FONDATION_MCP_SIGNIN_OPEN"]
                    ?? UserDefaults.standard.string(forKey: "FONDATION_MCP_SIGNIN_OPEN")
                if opensSignIn, forced == server { open = true }
            }
            .task { if store?.mcpSignIns[server] == nil { _ = await store?.mcpCheckSignIn(server: server) } }
            .sheet(isPresented: $open) {
                MobileMcpSignInSheet(
                    server: server,
                    onSignedIn: { doneRaw = (doneRaw.isEmpty ? "" : doneRaw + "\n") + server },
                    onTurnedOff: { turnedOffHere = true },
                    onMute: { mutedRaw = (mutedRaw.isEmpty ? "" : mutedRaw + "\n") + server }
                )
                .environment(\.timelineStore, store)
            }
        }
    }
}

struct MobileMcpSignInSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.timelineStore) private var store
    let server: String
    let onSignedIn: () -> Void
    let onTurnedOff: () -> Void
    let onMute: () -> Void
    @State private var pending: McpSignInPending?
    @State private var callbackUrl = ""
    @State private var busy = false
    @State private var error: String?
    @FocusState private var fieldFocused: Bool

    /// Fondation ne coupe que les serveurs qu'il donne lui-même aux agents (Settings > Tools sur Mac) ;
    /// pour les autres, la feuille propose « Don't ask again » (même alternance que T3).
    private var canTurnOff: Bool { store?.mcpServers.contains(where: { $0.name == server }) ?? false }
    private var trimmed: String { callbackUrl.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Approve access in your browser. It then opens a page that may not load: copy that page's address and paste it here.")
                        .font(.system(size: 14))
                        .lineSpacing(2)
                        .foregroundStyle(MT3.secondaryFg(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Button { Task { await openSignInPage() } } label: {
                        Label("Open sign-in page", systemImage: "globe")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(busy ? MT3.secondaryFg(scheme) : MT3.secondaryLabel(scheme))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(MT3.secondary(scheme), in: Capsule())
                            .overlay(Capsule().stroke(MT3.border(scheme), lineWidth: 1))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(MT3PressStyle())
                    .disabled(busy)
                    .accessibilityLabel("Open sign-in page")
                    if pending != nil {
                        TextField("http://127.0.0.1:…/callback?code=…", text: $callbackUrl)
                            .font(.system(size: 16))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .focused($fieldFocused)
                            .disabled(busy)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(MT3.cardAlt(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(MT3.border(scheme), lineWidth: 1))
                            .accessibilityLabel("Address of the page your browser opened")
                            .onSubmit { Task { await finish() } }
                    }
                    if let error {
                        Text(error)
                            .font(.system(size: 14))
                            .foregroundStyle(MT3.dangerFg(scheme))
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    if pending != nil {
                        MT3Button(label: busy ? "Finishing…" : "Finish sign-in", tone: .primary,
                                  disabled: busy || trimmed.isEmpty) { Task { await finish() } }
                    }
                    if canTurnOff {
                        MT3Button(label: "Turn off", disabled: busy) { Task { await turnOff() } }
                            .accessibilityLabel("Turn off \(server) for agents in Fondation")
                    } else {
                        MT3Button(label: "Don't ask again", disabled: busy) { onMute(); close() }
                    }
                    MT3Button(label: "Cancel") { close() }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Sign in to \(server)")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func close() { dismiss() }

    /// T3 : le premier appui démarre la connexion, les suivants rouvrent la même page.
    private func openSignInPage() async {
        guard let store else { error = "Couldn't reach this environment."; return }
        busy = true
        error = nil
        var page = pending
        if page == nil {
            switch await store.mcpSignInStart(server: server) {
            case .success(let p): page = p; pending = p
            case .failure(let e):
                busy = false
                error = e.localizedDescription
                return
            }
        }
        busy = false
        guard let url = page?.authorizationURL else { return }
        let opened = await UIApplication.shared.open(url)
        if !opened { error = "Could not open the sign-in page." }
    }

    private func finish() async {
        guard let store, let p = pending, !trimmed.isEmpty else { return }
        busy = true
        error = nil
        let result = await store.mcpSignInComplete(p, callback: trimmed)
        busy = false
        switch result {
        case .success:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onSignedIn()
            close()
        case .failure(let e):
            error = e.localizedDescription.isEmpty ? "The sign-in couldn't continue. Try again." : e.localizedDescription
        }
    }

    private func turnOff() async {
        guard let store else { return }
        busy = true
        await store.turnOffMcpServer(server)
        busy = false
        onTurnedOff()
        close()
    }
}
#endif
