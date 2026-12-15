import AppKit
import FondationKit
import SwiftUI

// Barre de compte en pied de sidebar (comme Claude, ChatGPT, Linear) : photo ou initiales,
// nom, e-mail masqué, et à droite la pastille de connexion du pied T3. Un clic ouvre un menu
// natif au-dessus de la barre ; déconnecté, la barre invite à se connecter.

/// Ce que la barre affiche, sans dépendre du store (aussi utilisé par les captures).
struct SidebarAccountSummary {
    enum State: Equatable { case loading, signedOut, pending, signedIn }
    var state: State
    var name: String = ""
    var detail: String = ""
    var initials: String = ""
    var seed: String = ""
    var image: CGImage?
    var approvalCode: String?

    @MainActor
    static func of(_ account: AccountStore?) -> SidebarAccountSummary {
        guard let account else { return SidebarAccountSummary(state: .loading) }
        guard account.isSignedIn else {
            return SidebarAccountSummary(state: .signedOut, name: "Sign in to Fondation", detail: "Sync across devices")
        }
        let p = account.profile
        let email = p?.email.trimmingCharacters(in: .whitespaces) ?? ""
        let display = p?.displayName.trimmingCharacters(in: .whitespaces) ?? ""
        let local = email.split(separator: "@").first.map(String.init) ?? ""
        let name = !display.isEmpty ? display : (!local.isEmpty ? local : "Fondation account")
        let pending = !account.isApproved
        let detail = pending ? "Waiting for approval" : (email.isEmpty ? "Fondation account" : compactMasked(email))
        return SidebarAccountSummary(state: pending ? .pending : .signedIn, name: name, detail: detail,
                                     initials: account.avatarInitials, seed: p?.id ?? account.session?.accountID ?? "",
                                     image: account.avatarImage,
                                     approvalCode: pending ? (p?.device.approvalCode ?? account.session?.approvalCode) : nil)
    }

    /// E-mail masqué comme dans les réglages (« a•••@example.com »), avec trois points fixes
    /// pour que le domaine tienne dans la barre.
    static func compactMasked(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return ProviderAccountEmail.masked(email) }
        return String(email[..<at].prefix(1)) + "•••" + email[at...]
    }
}

/// Pied de sidebar : barre de compte cliquable, puis l'élément de droite (pastille de connexion,
/// ou pastilles d'état du pied T3 quand il y en a).
struct SidebarAccountBar<Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    /// Ouvre les réglages, sur une page précise ou la dernière ouverte (nil).
    let openSettings: (SettingsPage?) -> Void
    let openUsage: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @State private var account: AccountStore? = AccountStore.isSharedLoaded ? AccountStore.shared : nil
    @State private var hover = false
    @State private var anchor = SidebarMenuAnchorBox()
    @State private var confirmSignOut = false

    var body: some View {
        let summary = SidebarAccountSummary.of(account)
        HStack(spacing: 4) {
            Button { tapped(summary) } label: {
                SidebarAccountBarLabel(summary: summary, hover: hover)
                    .background(SidebarMenuAnchor(box: anchor))
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .disabled(summary.state == .loading)
            .help(summary.state == .signedOut ? "Sign in to Fondation" : "Account")
            .accessibilityLabel(accessibility(summary))
            .accessibilityHint(summary.state == .signedOut ? "Opens account settings" : "Shows the account menu")
            trailing()
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .padding(.bottom, 6)
        .frame(height: 52)
        // Lecture du Trousseau hors du fil principal ; le profil en cache s'affiche aussitôt.
        .task { if account == nil { account = await AccountStore.loadShared() } }
        .confirmationDialog("Sign out of Fondation?", isPresented: $confirmSignOut) {
            Button("Sign out", role: .destructive) { Task { await account?.signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This Mac stops using Fondation Connect until you sign in again. Local environments keep working.")
        }
    }

    private func accessibility(_ s: SidebarAccountSummary) -> String {
        switch s.state {
        case .loading: "Account"
        case .signedOut: "Sign in to Fondation"
        case .pending: "Account, \(s.name), waiting for approval"
        case .signedIn: "Account, \(s.name)"
        }
    }

    private func tapped(_ s: SidebarAccountSummary) {
        switch s.state {
        case .loading: return
        case .signedOut: openSettings(.connect)
        case .pending, .signedIn: showMenu(s)
        }
    }

    /// Menu natif posé au-dessus de la barre, à sa largeur (comme Claude et ChatGPT).
    private func showMenu(_ s: SidebarAccountSummary) {
        guard let view = anchor.view else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(NSMenuItem.sectionHeader(title: s.state == .pending ? s.name : s.detail))
        if s.state == .pending {
            let code = s.approvalCode.map { "Approval code \($0)" } ?? "Approve this Mac from another device"
            let info = NSMenuItem(title: code, action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
        }
        menu.addItem(SidebarMenuItem.make("Account settings", symbol: "person.crop.circle") { openSettings(.connect) })
        menu.addItem(SidebarMenuItem.make("Machines", symbol: "desktopcomputer") { openSettings(.environments) })
        menu.addItem(.separator())
        menu.addItem(SidebarMenuItem.make("Usage", symbol: "chart.bar", key: "u") { openUsage() })
        menu.addItem(SidebarMenuItem.make("Settings…", symbol: "gearshape", key: ",") { openSettings(nil) })
        menu.addItem(.separator())
        menu.addItem(SidebarMenuItem.make("Sign out…", symbol: "rectangle.portrait.and.arrow.right") { confirmSignOut = true })
        menu.minimumWidth = view.bounds.width
        let gap: CGFloat = 6
        let y = view.isFlipped ? -gap : view.bounds.height + gap + menu.size.height
        let point = view.isFlipped ? NSPoint(x: 0, y: y - menu.size.height) : NSPoint(x: 0, y: y)
        menu.popUp(positioning: nil, at: point, in: view)
    }
}

/// Contenu de la barre. ViewThatFits : complet (deux lignes et chevron), puis sans chevron,
/// puis une ligne, puis la photo seule quand la sidebar est très étroite.
struct SidebarAccountBarLabel: View {
    @Environment(\.colorScheme) private var scheme
    let summary: SidebarAccountSummary
    var hover = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(avatar: 26, twoLines: true, chevron: true, textWidth: 108)
            row(avatar: 26, twoLines: true, chevron: false, textWidth: 72)
            row(avatar: 22, twoLines: false, chevron: false, textWidth: 44)
            avatar(22).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 10)
        }
        .frame(height: 44)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hover && summary.state != .loading ? T3.fg(scheme).opacity(scheme == .dark ? 0.06 : 0.07) : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func row(avatar size: CGFloat, twoLines: Bool, chevron: Bool, textWidth: CGFloat) -> some View {
        HStack(spacing: 9) {
            avatar(size)
            VStack(alignment: .leading, spacing: 1) {
                if summary.state == .loading {
                    RoundedRectangle(cornerRadius: 3).fill(T3.fg(scheme).opacity(0.07)).frame(width: 84, height: 9)
                    if twoLines { RoundedRectangle(cornerRadius: 3).fill(T3.fg(scheme).opacity(0.05)).frame(width: 120, height: 8).padding(.top, 4) }
                } else {
                    Text(summary.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(summary.state == .signedOut ? T3.text(scheme) : T3.textStrong(scheme))
                        .lineLimit(1).truncationMode(.tail)
                    if twoLines {
                        HStack(spacing: 5) {
                            if summary.state == .pending {
                                Circle().fill(FondationPalette.amber).frame(width: 5, height: 5)
                            }
                            Text(summary.detail)
                                .font(.system(size: 11.5))
                                .foregroundStyle(T3.fgMuted(scheme))
                                .lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
            }
            .frame(minWidth: 0, idealWidth: textWidth, maxWidth: .infinity, alignment: .leading)
            if chevron && summary.state != .loading {
                Image(systemName: summary.state == .signedOut ? "arrow.right" : "chevron.up.chevron.down")
                    .font(.system(size: summary.state == .signedOut ? 10 : 9, weight: .semibold))
                    .foregroundStyle(T3.fgMuted(scheme))
                    .opacity(hover ? 1 : 0.6)
                    .frame(width: 12)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
    }

    @ViewBuilder private func avatar(_ size: CGFloat) -> some View {
        switch summary.state {
        case .loading:
            Circle().fill(T3.fg(scheme).opacity(0.07)).frame(width: size, height: size)
        case .signedOut:
            ZStack {
                Circle().fill(T3.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.06))
                Image(systemName: "person.fill").font(.system(size: size * 0.42)).foregroundStyle(T3.fgMuted(scheme))
            }
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(T3.fg(scheme).opacity(0.10), lineWidth: 0.5))
        case .pending, .signedIn:
            AccountAvatarBadge(image: summary.image, initials: summary.initials, seed: summary.seed, size: size)
        }
    }
}

// MARK: - NSMenu

/// Vue AppKit sous la barre, pour placer le menu natif.
@MainActor final class SidebarMenuAnchorBox {
    weak var view: NSView?
}

private struct SidebarMenuAnchor: NSViewRepresentable {
    let box: SidebarMenuAnchorBox
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        box.view = v
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { box.view = nsView }
}

/// Entrée de menu à fermeture : la cible est gardée par `representedObject`.
@MainActor private final class SidebarMenuItem: NSObject {
    private let run: () -> Void
    private init(_ run: @escaping () -> Void) { self.run = run }
    @objc private func fire() { run() }

    static func make(_ title: String, symbol: String, key: String = "", action: @escaping () -> Void) -> NSMenuItem {
        let target = SidebarMenuItem(action)
        let item = NSMenuItem(title: title, action: #selector(fire), keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : [.command]
        item.target = target
        item.representedObject = target
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }
}
