import FondationKit
import SwiftUI
import UIKit

// [ios-screens] T3 iOS features/threads/ThreadGuestShareSheet.tsx (route ThreadGuestShare, feuille 0.5) :
// "Share with guest". Avant le lien : icône person.badge.plus, texte d'avertissement, état du lien actif
// ("A guest link is active. A new link ends the current one." / "<nom> is a guest. A new link ends their
// access." / "The link works once and expires in 24 hours."), messages invités en attente, erreur, bouton
// "Create link" / "Create new link" / "Creating link…" / "Try again". Après : l'adresse, "Send it to one
// person. It works once and expires in 24 hours.", "Copy" (puis "Copied") et "Share".
// Démon : /api/threads/<id>/guest-share et /guest/<jeton> (crates/fondation-remote/src/screens_extras.rs).

enum MobileScreensGuestShare {
    struct Message: Decodable, Equatable { let id: String; let text: String; let status: String }
    struct Share: Decodable, Equatable {
        let id: String
        let createdAtMs: Int64
        let expiresAtMs: Int64
        let guestName: String?
        let messages: [Message]
        enum CodingKeys: String, CodingKey {
            case id, messages, createdAtMs = "created_at_ms", expiresAtMs = "expires_at_ms", guestName = "guest_name"
        }
    }
    struct Created: Decodable { let url: String; let share: Share }

    /// T3 threadRuntimeCanArchive : un fil qui tourne ne part pas sur une autre machine.
    static func isRunning(_ t: ThreadSummary) -> Bool {
        ["running", "starting", "awaiting_input", "awaiting_approval"].contains(t.runState.kind)
    }
}

struct MobileScreensGuestShareSheet: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    @Environment(\.dismiss) private var dismiss
    @State private var loaded = false
    @State private var deleted = false
    @State private var active: MobileScreensGuestShare.Share?
    @State private var creating = false
    @State private var failed: String?
    @State private var created: MobileScreensGuestShare.Created?
    @State private var copied = false
    @State private var alert: (String, String)?

    private var pending: Bool { active?.messages.contains { $0.status == "pending" } ?? false }
    private var url: URL { store.baseURL.appendingPathComponent("api/threads").appendingPathComponent(threadId).appendingPathComponent("guest-share") }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let created { linkView(created) } else { intro }
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 24)
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Share with guest")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                        .disabled(creating)
                }
            }
        }
        .interactiveDismissDisabled(creating) // le lien n'est montré qu'une fois
        .task { await load() }
        .alert(alert?.0 ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(alert?.1 ?? "") }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "person.badge.plus").font(.system(size: 18)).foregroundStyle(T3M.fg)
                    .frame(width: 40, height: 40)
                    .background(T3M.card, in: Circle())
                    .overlay(Circle().stroke(T3M.borderSubtle))
                    .accessibilityHidden(true)
                Text("The guest sees the thread as you do, including command output and the agent's reasoning. Each message they send waits for you.")
                    .font(.system(size: 14)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 6) {
                if !loaded {
                    Text(deleted ? "This thread was deleted." : "Checking for an active link…").font(.system(size: 14)).foregroundStyle(T3M.muted)
                } else if let active {
                    Text(active.guestName.map { "\($0) is a guest. A new link ends their access." } ?? "A guest link is active. A new link ends the current one.")
                        .font(.system(size: 14)).foregroundStyle(T3M.fg)
                } else {
                    Text("The link works once and expires in 24 hours.").font(.system(size: 14)).foregroundStyle(T3M.fg)
                }
                if pending {
                    Text("Send or dismiss pending guest messages in the thread before creating a new link.")
                        .font(.system(size: 14)).foregroundStyle(T3M.muted)
                }
                if let failed {
                    Text(failed).font(.system(size: 14)).foregroundStyle(T3M.danger)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            Button { Task { await create() } } label: {
                HStack(spacing: 8) {
                    if creating { ProgressView().tint(.white) }
                    Text(creating ? "Creating link…" : failed != nil ? "Try again" : active != nil ? "Create new link" : "Create link")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 48)
                .background(T3M.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(creating || !loaded || pending || deleted)
            .opacity(creating || !loaded || pending || deleted ? 0.5 : 1)
        }
    }

    private func linkView(_ c: MobileScreensGuestShare.Created) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text(c.url).font(.system(size: 14)).foregroundStyle(T3M.fg).lineLimit(3).textSelection(.enabled)
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(T3M.borderSubtle))
                Text("Send it to one person. It works once and expires in 24 hours.")
                    .font(.system(size: 12)).foregroundStyle(T3M.muted).padding(.horizontal, 4)
            }
            HStack(spacing: 12) {
                Button { copy(c.url) } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg)
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .background(T3M.fg.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                Button { share(c.url) } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .background(T3M.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func load() async {
        let thread = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/threads").appendingPathComponent(threadId).appending(queryItems: [URLQueryItem(name: "limit", value: "1")]))
        if (thread?.1 as? HTTPURLResponse)?.statusCode != 200 { deleted = true; return }
        if let (d, r) = try? await URLSession.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 {
            active = try? JSONDecoder().decode(MobileScreensGuestShare.Share?.self, from: d)
        }
        loaded = true
    }

    private func create() async {
        if pending {
            alert = ("Guest messages are waiting", "Send or dismiss pending guest messages in the thread before creating a new link.")
            return
        }
        creating = true
        failed = nil
        if UserDefaults.standard.string(forKey: "FONDATION_GUEST_SLOW") == "1" { try? await Task.sleep(for: .seconds(3)) } // preuve robot
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        defer { creating = false }
        guard UserDefaults.standard.string(forKey: "FONDATION_GUEST_FAIL") != "1",
              let (d, r) = try? await URLSession.shared.data(for: req) else {
            failed = "Could not create a guest link."
            return
        }
        guard (r as? HTTPURLResponse)?.statusCode == 200, let c = try? JSONDecoder().decode(MobileScreensGuestShare.Created.self, from: d) else {
            let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            failed = text.isEmpty ? "Could not create a guest link." : text
            return
        }
        created = c
        active = c.share
    }

    private func copy(_ s: String) {
        UIPasteboard.general.string = s
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
    }

    private func share(_ s: String) {
        guard let u = URL(string: s) else { alert = ("Could not share the link", "Copy it instead."); return }
        let sheet = UIActivityViewController(activityItems: [u], applicationActivities: nil)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard var top = scene?.keyWindow?.rootViewController else { alert = ("Could not share the link", "Copy it instead."); return }
        while let p = top.presentedViewController { top = p }
        sheet.popoverPresentationController?.sourceView = top.view
        top.present(sheet, animated: true)
    }
}

// [guest] T3 iOS features/threads/ThreadGuestShareBar.tsx : en fin de fil, l'état du lien invité
// ("{guestName} is a guest", "Stop sharing") et les messages de l'invité en attente, chacun envoyé à
// l'agent ("Send") ou écarté ("Dismiss") par le propriétaire. Vues partagées avec le Mac (FondationKit
// GuestShareViews.swift), suivies par GuestShareMonitor.
struct MobileGuestShareBar: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    @State private var monitor = GuestShareMonitor()

    var body: some View {
        VStack(alignment: .trailing, spacing: 12) {
            GuestPendingMessagesView(monitor: monitor, store: store)
            HStack { Spacer(minLength: 0); GuestShareBanner(monitor: monitor, store: store) }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .task(id: threadId) { monitor.watch(store, threadId: threadId) }
        .onDisappear { monitor.watch(store, threadId: nil) }
    }
}
