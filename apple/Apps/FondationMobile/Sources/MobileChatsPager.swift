import SwiftUI

// iPhone Chats (owner review 2026-12-20): the full list is a page that slides in FROM THE LEFT over
// the new chat, like a sidebar that takes the whole screen. The account button opens it; a swipe from
// right to left anywhere near the right edge, or the pencil, slides it back. A swipe from the left
// edge of the new chat pulls it in. Both follow the finger, cancel when let go short, and turn into
// a crossfade with Reduce Motion. A chat opened from the list still pushes from the right, in the
// list's own navigation stack, with the system Back swipe.
//
// `path` stays the one source of truth for the Chats tab: `[.chatsList, ...]` means the list is open
// (its stack holds the rest), anything else is the new chat's stack. Launch routes, notifications and
// the tab bar rule (`path == [.chatsList]`) keep working unchanged.
//
// A slide only moves the two pages, it never evaluates them: where the slide is lives in
// MobilePagerMotion, which moves their layers, and each page is evaluated again only when its key
// changes (MobilePagerPage). Held as state of the pager, it computed the whole list of chats and the
// new chat again at every frame of a slide.

struct MobileChatsPager<Home: View, List: View>: View {
    let enabled: Bool
    @Binding var path: [MobileRoute]
    var onListOpened: () -> Void = {}
    /// A slide back to the new chat has settled.
    var onListClosed: () -> Void = {}
    @ViewBuilder let home: (Binding<[MobileRoute]>) -> Home
    @ViewBuilder let list: (Binding<[MobileRoute]>) -> List

    @State private var motion = MobilePagerMotion()
    @State private var dragging = false
    @State private var tabBar = MobilePagerTabBar()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(enabled: Bool, path: Binding<[MobileRoute]>, onListOpened: @escaping () -> Void = {},
         onListClosed: @escaping () -> Void = {},
         @ViewBuilder home: @escaping (Binding<[MobileRoute]>) -> Home,
         @ViewBuilder list: @escaping (Binding<[MobileRoute]>) -> List) {
        self.enabled = enabled
        _path = path
        self.onListOpened = onListOpened
        self.onListClosed = onListClosed
        self.home = home
        self.list = list
    }

    private var listOpen: Bool { path.first == .chatsList }

    private var homePath: Binding<[MobileRoute]> {
        Binding(get: { listOpen ? [] : path },
                set: { new in if !listOpen || !new.isEmpty { path = new } })
    }

    private var listPath: Binding<[MobileRoute]> {
        Binding(get: { listOpen ? Array(path.dropFirst()) : [] },
                set: { new in if listOpen { path = [.chatsList] + new } })
    }

    var body: some View {
        if enabled { pager } else { home($path) }
    }

    // Both pages stay alive and laid out the whole time; a slide only moves their layers (and the tab
    // bar with the list) and never changes a page's place, size or identity. The system tab bar stays
    // shown on both pages (MobileNativeRoot.showsTabBarInChats), so the safe area never changes during
    // or at the end of a slide; the new chat lays out against the window's own bottom inset.
    private var pager: some View {
        GeometryReader { geo in
            // A page reaches the edges of the window, beside a rail too (iPhone Duo): it slides out whole.
            let width = max(geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing, 1)
            ZStack(alignment: .leading) {
                homePage
                listPage
            }
            .background { MobilePagerTabBarLink(motion: tabBar).allowsHitTesting(false).accessibilityHidden(true) }
            // The width is read by the slides that start outside this layout (a tap, a swipe's end).
            .onChange(of: width, initial: true) { _, w in
                tabBar.width = w
                place(motion.progress)
            }
        }
        .onAppear {
            #if DEBUG
            MobilePagerWalk.shared.page = { motion.list.navigation?.view }
            MobilePagerWalk.shared.finger = { finger in
                switch finger {
                case .move(true, let x): pullList(x)
                case .move(false, let x): pushList(x)
                case .lift(true, _, let predicted): releasePull(predicted)
                case .lift(false, _, let predicted): releasePush(predicted)
                }
            }
            #endif
            dragging = held != nil
            place(held ?? (listOpen ? 1 : 0), resting: held == nil)
        }
        .onDisappear { tabBar.release() }
        .onChange(of: listOpen) { _, open in
            // A swipe already slid there (and set the path): no second slide.
            guard !dragging, motion.progress != (open ? 1 : 0) else { return }
            if open { onListOpened() }
            move(to: open ? 1 : 0)
        }
        .onChange(of: reduceMotion) { _, _ in place(motion.progress) }
    }

    /// Captures of the slide (NAV1): -FONDATION_PAGER_PROGRESS 0.4 holds the list part way in. Debug only.
    private var held: CGFloat? {
        #if DEBUG
        guard listOpen, let v = UserDefaults.standard.string(forKey: "FONDATION_PAGER_PROGRESS"), let d = Double(v) else { return nil }
        return CGFloat(min(max(d, 0), 1))
        #else
        return nil
        #endif
    }

    private var homePage: some View {
        home(homePath)
            // The tab bar's part of the safe area is the list's, never the new chat's. The new chat sits in
            // its own navigation stack, whose inset comes from UIKit: nothing set here reaches it, so its
            // screen takes the bar's part back itself (MobileShellView, MobileHomeInset).
            .environment(\.mobileHomeWindowBottom, tabBar.windowBottom)
            .environment(\.mobilePagerLayer, motion.home)
            .environment(\.mobilePageOnScreen, !listOpen)
            .overlay { MobilePagerShadeView(shade: motion.shade).ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true) }
            .modifier(MobilePagerHomeReach(motion: motion))
            .overlay(alignment: .leading) {
                if !listOpen && path.isEmpty { openEdge }
            }
    }

    private var listPage: some View {
        list(listPath)
            .environment(\.mobilePagerLayer, motion.list)
            .environment(\.mobilePageOnScreen, listOpen)
            .modifier(MobilePagerListOpacity(motion: motion, open: listOpen, fades: reduceMotion))
            .overlay(alignment: .trailing) {
                if listOpen && path.count == 1 { closeEdge }
            }
            .modifier(MobilePagerListReach(motion: motion, open: listOpen))
            .accessibilityAction(.escape) { close() }
            .zIndex(1)
    }

    /// Slides to `target` with the interruptible spring, the tab bar with it.
    private func move(to target: CGFloat) {
        tabBar.apply(target, width: tabBar.width, fade: reduceMotion, animated: true)
        motion.slide(to: target, width: tabBar.width, fades: reduceMotion) { if target == 0 { onListClosed() } }
    }

    /// Puts the pages at `value` at once. `resting` nil: only the width changed, a slide in progress still ends.
    private func place(_ value: CGFloat, resting: Bool? = nil) {
        tabBar.apply(value, width: tabBar.width, fade: reduceMotion, animated: false)
        motion.place(value, width: tabBar.width, fades: reduceMotion, resting: resting)
    }

    /// Follows the finger, no animation.
    private func track(_ value: CGFloat) {
        dragging = true
        place(value, resting: false)
    }

    private func close() {
        move(to: 0)
        path = []
    }

    /// Left edge of the new chat: pull the list in.
    private var openEdge: some View {
        Color.clear
            .frame(width: 20)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { v in pullList(v.translation.width) }
                .onEnded { v in releasePull(v.predictedEndTranslation.width) })
            .accessibilityHidden(true)
    }

    /// Right side of the list: swipe right to left to slide it back to the new chat. A strip, so the
    /// rows keep their own swipe actions.
    /// The strip starts under the header: over it, it took the taps of the header's trailing round
    /// buttons (New chat, the search's Close), which did nothing on their right half (BT1). It is
    /// also narrower than the rows' trailing margin, so a trailing row button keeps its whole target.
    private var closeEdge: some View {
        Color.clear
            .frame(width: 16)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .padding(.top, 150)
            .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { v in pushList(v.translation.width) }
                .onEnded { v in releasePush(v.predictedEndTranslation.width) })
            .accessibilityHidden(true)
    }

    private func pullList(_ x: CGFloat) {
        guard x > 0 else { return }
        track(min(1, x / tabBar.width))
    }

    private func releasePull(_ predicted: CGFloat) {
        let open = predicted > tabBar.width * 0.45 || motion.progress > 0.5
        move(to: open ? 1 : 0)
        dragging = false
        if open { path = [.chatsList]; onListOpened() }
    }

    private func pushList(_ x: CGFloat) {
        guard x < 0 else { return }
        track(max(0, 1 + x / tabBar.width))
    }

    private func releasePush(_ predicted: CGFloat) {
        let close = -predicted > tabBar.width * 0.45 || motion.progress < 0.5
        move(to: close ? 0 : 1)
        dragging = false
        if close { path = [] }
    }
}

/// The new chat under the list. Fully covered and at rest: drawn at zero opacity, so neither VoiceOver
/// nor the audit finds its texts under the list (its state stays alive).
private struct MobilePagerHomeReach: ViewModifier {
    let motion: MobilePagerMotion

    func body(content: Content) -> some View {
        content.accessibilityHidden(motion.listAhead).opacity(motion.listIn && motion.resting ? 0 : 1)
    }
}

/// The list out of the screen is not drawn. Reduce Motion: it fades instead of moving.
private struct MobilePagerListOpacity: ViewModifier {
    let motion: MobilePagerMotion
    let open: Bool
    let fades: Bool

    func body(content: Content) -> some View {
        content.opacity(fades ? motion.fade : motion.listHidden(open: open) ? 0 : 1)
    }
}

/// The list out of the screen takes no touch and leaves VoiceOver.
private struct MobilePagerListReach: ViewModifier {
    let motion: MobilePagerMotion
    let open: Bool

    func body(content: Content) -> some View {
        content.allowsHitTesting(motion.listTakesTouches).accessibilityHidden(motion.listHidden(open: open))
    }
}
