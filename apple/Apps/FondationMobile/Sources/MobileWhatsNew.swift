import FondationKit
import SwiftUI

// Release notes on iPhone and iPad: a half-height sheet shown once per notes edition, the first time
// the app is connected to a Mac after an update. `-FONDATION_WHATS_NEW 1` shows it at every launch
// (proofs).

/// One edition of the release notes. Bump `id` when the items change, so the sheet shows again.
enum MobileWhatsNew {
    static let id = "2026-12-bots"

    struct Item: Identifiable {
        let id = UUID()
        let icon: String
        let title: String
        let detail: String
    }

    static let items: [Item] = [
        Item(icon: "person.2.badge.gearshape", title: "Bots",
             detail: "A bot works on your Mac on its own. Create one from Chats, then Bots."),
        Item(icon: "hand.raised", title: "Approvals from your iPhone",
             detail: "A bot asks before sensitive steps. Approve them right in its conversation."),
        Item(icon: "stop.circle", title: "Stop all",
             detail: "One tap stops every bot, wherever it is in its turn."),
    ]

    private static let seenKey = "fondation.whatsNew.seen"

    static var forced: Bool { UserDefaults.standard.string(forKey: "FONDATION_WHATS_NEW") == "1" }

    static var isPending: Bool {
        forced || UserDefaults.standard.string(forKey: seenKey) != id
    }

    static func markSeen() { UserDefaults.standard.set(id, forKey: seenKey) }
}

struct MobileWhatsNewSheet: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: "sparkles")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(T3M.primary)
                .frame(maxWidth: .infinity)
                .padding(.top, 34)
                .accessibilityHidden(true)
            Text("What's new")
                .font(.system(size: 34, weight: .semibold, design: .serif))
                .foregroundStyle(T3M.fg)
                .padding(.top, 22)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(MobileWhatsNew.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                            Text(item.detail).font(.system(size: 16)).foregroundStyle(T3M.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 18)
            }
            .scrollBounceBehavior(.basedOnSize)
            Button(action: onContinue) {
                Text("Continue")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(Color.white, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 16)
            .padding(.bottom, 8)
        }
        .padding(.horizontal, 26)
        .presentationDetents([.fraction(0.66), .large])
        .presentationCornerRadius(36)
        .presentationBackground(T3M.groupedCard)
        .interactiveDismissDisabled(false)
    }
}

private struct MobileWhatsNewHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var showing = false
    @State private var checked = false

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showing, onDismiss: MobileWhatsNew.markSeen) {
                MobileWhatsNewSheet { showing = false }
            }
            // Only once a Mac is connected: never over the sign-in or onboarding screens.
            .onChange(of: store.isConnected, initial: true) { _, connected in
                guard connected, !checked else { return }
                checked = true
                guard MobileWhatsNew.isPending else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    showing = true
                }
            }
    }
}

extension View {
    /// Release notes sheet, once per edition (`MobileWhatsNew.id`).
    func mobileWhatsNew(store: FondationStoreViewModel) -> some View {
        modifier(MobileWhatsNewHost(store: store))
    }
}
