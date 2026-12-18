import FondationKit
import SwiftUI

// Release notes on iPhone and iPad: a half-height sheet shown once per notes edition, the first time
// the app is connected to a Mac after an update. `-FONDATION_WHATS_NEW 1` shows it at every launch
// (proofs); `-FONDATION_WHATS_NEW 0` never shows it (the E2E user bench).

/// One edition of the release notes. Bump `id` when the items change, so the sheet shows again.
enum MobileWhatsNew {
    static let id = "2026-12-bots-visual"

    struct Item: Identifiable {
        let id = UUID()
        /// Thumbnail in Assets.xcassets (WhatsNew/<name>), 192 px JPEG.
        let image: String
        let title: String
        let detail: String
    }

    /// Hero image at the top of the sheet (WhatsNew/hero, 1200 x 800 JPEG).
    static let hero = "WhatsNew/hero"

    static let items: [Item] = [
        Item(image: "WhatsNew/bots", title: "Bots",
             detail: "A bot works on your Mac on its own. Find yours in \"Your bots\" at the top of Chats, or under Bots in the Mac sidebar."),
        Item(image: "WhatsNew/approvals", title: "Approvals from your iPhone",
             detail: "A bot asks before sensitive steps. Approve them right in its conversation."),
        Item(image: "WhatsNew/stop-all", title: "Stop all",
             detail: "One tap stops every bot, wherever it is in its turn."),
    ]

    private static let seenKey = "fondation.whatsNew.seen"

    static var forced: Bool { UserDefaults.standard.string(forKey: "FONDATION_WHATS_NEW") == "1" }

    static var isPending: Bool {
        if UserDefaults.standard.string(forKey: "FONDATION_WHATS_NEW") == "0" { return false }
        return forced || UserDefaults.standard.string(forKey: seenKey) != id
    }

    static func markSeen() { UserDefaults.standard.set(id, forKey: seenKey) }
}

/// Release notes sheet: hero image edge to edge that fades into the sheet, serif title, then one row
/// per item with its thumbnail. Rows come in one after the other (all at once with Reduce Motion).
struct MobileWhatsNewSheet: View {
    let onContinue: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = 0

    private static let heroHeight: CGFloat = 220

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    hero
                    Text("What's new")
                        .font(.scaled(34, weight: .semibold, design: .serif))
                        .foregroundStyle(T3M.fg)
                        .padding(.top, -36)
                        .opacity(shown > 0 ? 1 : 0)
                        .offset(y: shown > 0 ? 0 : 10)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, 26)
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(Array(MobileWhatsNew.items.enumerated()), id: \.element.id) { i, item in
                            row(item)
                                .opacity(shown > i + 1 ? 1 : 0)
                                .offset(y: shown > i + 1 ? 0 : 14)
                        }
                    }
                    .padding(.top, 24)
                    .padding(.horizontal, 26)
                    .padding(.bottom, 12)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .ignoresSafeArea(edges: .top)
            Button(action: onContinue) {
                Text("Continue")
                    .font(.scaled(17, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(Color.white, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 26)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .opacity(shown > MobileWhatsNew.items.count ? 1 : 0)
        }
        .presentationDetents([.fraction(0.82), .large])
        .presentationCornerRadius(36)
        .presentationBackground(T3M.groupedCard)
        .interactiveDismissDisabled(false)
        .task { await reveal() }
    }

    /// Edge to edge, cropped to a band, faded into the sheet background at the bottom.
    private var hero: some View {
        Image(MobileWhatsNew.hero)
            .resizable()
            .scaledToFill()
            .frame(height: Self.heroHeight)
            .frame(maxWidth: .infinity)
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.55),
                                       .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .scaleEffect(shown > 0 || reduceMotion ? 1 : 1.06)
            .opacity(shown > 0 || reduceMotion ? 1 : 0)
            .accessibilityHidden(true)
    }

    private func row(_ item: MobileWhatsNew.Item) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Image(item.image)
                .resizable()
                .scaledToFill()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(T3M.fg.opacity(0.08), lineWidth: 0.5))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.scaled(17, weight: .semibold)).foregroundStyle(T3M.fg)
                Text(item.detail).font(.scaled(15)).foregroundStyle(T3M.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    /// Hero and title first, then each row 90 ms apart, then the button.
    private func reveal() async {
        let steps = MobileWhatsNew.items.count + 2
        if reduceMotion { shown = steps; return }
        try? await Task.sleep(for: .milliseconds(120))
        withAnimation(.easeOut(duration: 0.6)) { shown = 1 }
        for step in 2...steps {
            try? await Task.sleep(for: .milliseconds(step == 2 ? 220 : 90))
            withAnimation(.spring(response: 0.5, dampingFraction: 0.86)) { shown = step }
        }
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
