import FondationKit
import SwiftUI
import UIKit

// Home screen, Claude iOS app structure: the root of the Chats stack is a new chat (logo, serif greeting,
// composer), with a round glass menu button top left that opens the chats list as a full-screen page over
// the home (slides in from the left), the account bubble top right, and a bottom bar of icon tabs (selected
// tab in a soft pill) under the composer. The chats list itself is MobileChatsListScreen, unchanged.

// MARK: - Keyboard

/// Keyboard shown or hidden, for the home tab bar (hidden while typing, like the Claude app).
@Observable @MainActor final class MobileKeyboard {
    static let shared = MobileKeyboard()
    private(set) var visible = false

    private init() {
        let c = NotificationCenter.default
        c.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MobileKeyboard.shared.visible = true }
        }
        c.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MobileKeyboard.shared.visible = false }
        }
    }
}

// MARK: - Home screen

/// Root of the Chats stack: the new chat draft with the home chrome around it.
struct MobileHomeScreen: View {
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    let projectId: String?
    /// iPhone: menu button that opens the full-screen chats list. iPad keeps its sidebar, so no menu button.
    var onMenu: (() -> Void)? = nil
    /// Room kept under the composer for the bottom tab bar (0 while the keyboard is up).
    var bottomInset: CGFloat = 0
    @State private var settingsOpen = false

    var body: some View {
        MobileShellView(store: store, voice: voice, embeddedProjectId: projectId, embedded: true, homeDraft: true)
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: bottomInset) }
            .toolbar {
                if let onMenu {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onMenu) { MobileMenuGlyph() }
                            .accessibilityLabel("Chats")
                            .accessibilityHint("Opens the list of chats.")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { settingsOpen = true } label: { MobileAccountBubble().mobileZoomSource(.settings, cornerRadius: 14) }
                        .accessibilityLabel("Settings")
                        .accessibilityHint("Opens settings and your Fondation account.")
                }
            }
            .fullScreenCover(isPresented: $settingsOpen) {
                MobileSettingsTab(store: store, onClose: { settingsOpen = false }).mobileZoomDestination(.settings)
            }
            .sensoryFeedback(.impact(weight: .light), trigger: settingsOpen) { _, open in open }
    }
}

/// Two-line menu glyph of the Claude app: a long line over a shorter one, both left aligned.
struct MobileMenuGlyph: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Capsule().frame(width: 18, height: 2)
            Capsule().frame(width: 11, height: 2)
        }
        .foregroundStyle(T3M.fg)
        .frame(width: 22, height: 22, alignment: .leading)
        .padding(.leading, 2)
        .accessibilityHidden(true)
    }
}

// MARK: - Full-screen chats list

/// Chats list as a full-screen page over the whole app (tab bar included). It slides in from the left
/// with a spring and follows the finger: from the left screen edge of the home to open, from its right
/// screen edge to close (the rows keep their own swipe actions). Close button top left (`onClose` of
/// the content), or a chat picked.
struct MobileHomeChatsPage<Main: View, Page: View>: View {
    @Binding var isOpen: Bool
    /// Edge swipe to open: on the home only (elsewhere the edge belongs to the system back swipe).
    let edgeSwipeEnabled: Bool
    @ViewBuilder let main: () -> Main
    @ViewBuilder let page: () -> Page
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Finger travel of the current drag (positive to the right).
    @State private var drag: CGFloat = 0
    @State private var dragging = false

    static var spring: Animation { .spring(response: 0.38, dampingFraction: 0.9) }
    private var animation: Animation { reduceMotion ? .easeOut(duration: 0.18) : Self.spring }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing
            let base: CGFloat = isOpen ? width : 0
            let shown = min(max(base + drag, 0), width)
            let progress = width > 0 ? shown / width : 0
            ZStack(alignment: .leading) {
                main()
                    // The home recedes a little behind the page (none with Reduce Motion).
                    .scaleEffect(reduceMotion ? 1 : 1 - 0.04 * progress, anchor: .trailing)
                    .accessibilityHidden(isOpen)
                Color.black.opacity(0.45 * progress)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                page()
                    .frame(width: geo.size.width)
                    .frame(maxHeight: .infinity)
                    .background {
                        T3M.screen
                            .shadow(color: .black.opacity(progress > 0 && progress < 1 ? 0.45 : 0), radius: 24, x: 6)
                            .ignoresSafeArea()
                    }
                    .offset(x: shown - width)
                    .opacity(progress > 0 ? 1 : 0)
                    .allowsHitTesting(isOpen && !dragging)
                    .accessibilityHidden(!isOpen)
                if edgeSwipeEnabled && !isOpen {
                    edgeStrip(width: width).frame(maxWidth: .infinity, alignment: .leading)
                }
                if isOpen {
                    edgeStrip(width: width).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: isOpen)
    }

    private func edgeStrip(width: CGFloat) -> some View {
        Color.clear
            .frame(width: 16)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(dragGesture(width: width))
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }

    private func set(_ open: Bool) {
        withAnimation(animation) { isOpen = open; drag = 0 }
    }

    private func dragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { v in
                dragging = true
                drag = v.translation.width
            }
            .onEnded { v in
                dragging = false
                // Decide on where the page would land with the release speed, not only where it is.
                let projected = (isOpen ? width : 0) + v.predictedEndTranslation.width
                set(projected > width / 2)
            }
    }
}

/// Close button of the full-screen chats list: back to the home.
struct MobileChatsPageCloseItem: ViewModifier {
    let onClose: () -> Void
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(T3M.fg)
                }
                .accessibilityLabel("Close chats")
                .accessibilityHint("Back to the home screen.")
            }
        }
    }
}

// MARK: - Bottom tab bar

/// Floating Liquid Glass tab bar of the home (iOS 26): one glass capsule over the content, icons only,
/// the selected tab in an interactive glass pill that slides from tab to tab. Same destinations as the
/// old floating dock (Chats, Pull requests, Usage); Settings stays behind the account bubble.
/// iOS 18: thin material capsule with a hairline border.
struct MobileHomeTabBar: View {
    @Binding var selection: MobileTab
    /// Chats tapped while already on Chats: back to the home (new chat).
    let onReselectChats: () -> Void
    @Namespace private var pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Room the bar takes above the home indicator (capsule + gap); the home keeps it under its composer.
    static let height: CGFloat = 66
    private static let capsuleHeight: CGFloat = 58

    private struct Item: Identifiable {
        let tab: MobileTab
        let label: String
        let icon: Image
        let selectedIcon: Image
        var id: MobileTab { tab }
    }

    private var items: [Item] {
        [
            Item(tab: .chats, label: "Chats", icon: Image(systemName: "bubble.left.and.text.bubble.right"),
                 selectedIcon: Image(systemName: "bubble.left.and.text.bubble.right.fill")),
            Item(tab: .pullRequests, label: "Pull requests", icon: MobileTabGlyph.pullRequest, selectedIcon: MobileTabGlyph.pullRequest),
            Item(tab: .usage, label: "Usage", icon: Image(systemName: "chart.bar.xaxis"), selectedIcon: Image(systemName: "chart.bar.xaxis")),
        ]
    }

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 0) { bar(glass: true) }
            } else {
                bar(glass: false)
            }
        }
        .padding(.horizontal, 24)
        .frame(height: Self.height, alignment: .top)
        .sensoryFeedback(.selection, trigger: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tabs")
    }

    @ViewBuilder
    private func bar(glass: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                let on = selection == item.tab
                Button {
                    if on { if item.tab == .chats { onReselectChats() } } else {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) { selection = item.tab }
                    }
                } label: {
                    (on ? item.selectedIcon : item.icon)
                        .resizable()
                        .renderingMode(.template)
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .foregroundStyle(on ? T3M.fg : T3M.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.capsuleHeight - 10)
                        .background {
                            if on { selectedPill(glass: glass).matchedGeometryEffect(id: "pill", in: pill) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(MobileTabPressStyle())
                .accessibilityLabel(item.label)
                .accessibilityAddTraits(on ? [.isSelected] : [])
            }
        }
        .padding(5)
        .frame(height: Self.capsuleHeight)
        .modifier(MobileTabBarSurface(glass: glass))
    }

    @ViewBuilder
    private func selectedPill(glass: Bool) -> some View {
        if #available(iOS 26.0, *), glass {
            Capsule().fill(T3M.fg.opacity(0.08)).glassEffect(.regular.interactive(), in: Capsule())
        } else {
            Capsule().fill(T3M.fg.opacity(0.12))
        }
    }
}

/// Surface of the tab bar capsule: Liquid Glass on iOS 26, thin material and hairline before.
private struct MobileTabBarSurface: ViewModifier {
    let glass: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), glass {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(T3M.border))
                .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        }
    }
}

/// Light press feedback on a tab icon.
private struct MobileTabPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Titre de page commun aux onglets (Chats, Pull requests, Usage) : la même voix serif que
/// le salut de l'accueil, sans graisse, pour un en-tête calme et identique partout.
struct MobilePageTitle: View {
    let text: String
    /// Chevron discret quand le titre ouvre un menu (Pull requests / Issues).
    var menu = false
    var body: some View {
        HStack(spacing: 6) {
            Text(text).font(.system(size: 24, weight: .regular, design: .serif)).foregroundStyle(T3M.fg)
            if menu {
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(T3M.muted)
            }
        }
        .fixedSize()
    }
}
