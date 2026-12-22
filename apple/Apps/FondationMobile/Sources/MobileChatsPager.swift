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

struct MobileChatsPager<Home: View, List: View>: View {
    let enabled: Bool
    @Binding var path: [MobileRoute]
    var onListOpened: () -> Void = {}
    /// A slide back to the new chat has settled.
    var onListClosed: () -> Void = {}
    @ViewBuilder let home: (Binding<[MobileRoute]>) -> Home
    @ViewBuilder let list: (Binding<[MobileRoute]>) -> List

    /// 0: new chat, 1: list fully in.
    @State private var progress: CGFloat = 0
    @State private var dragging = false
    /// No slide running: the page that is fully covered can leave the screen and VoiceOver.
    @State private var resting = true
    @State private var slide = 0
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

    private var spring: Animation { reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: MobilePagerTabBar.springDuration, bounce: MobilePagerTabBar.springBounce) }

    // Both pages stay alive and laid out the whole time; a slide only moves them (one offset each,
    // the tab bar with the list) and never changes a page's size or identity. The system tab bar stays
    // shown on both pages (MobileNativeRoot.showsTabBarInChats), so the safe area never changes during
    // or at the end of a slide; the new chat lays out against the window's own bottom inset.
    private var pager: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                homePage(width: width)
                listPage(width: width)
            }
            .background { MobilePagerTabBarLink(motion: tabBar).allowsHitTesting(false).accessibilityHidden(true) }
            // The width is read by the slides that start outside this layout (a tap, a swipe's end).
            .onChange(of: width, initial: true) { _, w in
                tabBar.width = w
                tabBar.apply(progress, width: w, fade: reduceMotion, animated: false)
            }
        }
        .onAppear {
            progress = listOpen ? 1 : 0
            #if DEBUG
            // Captures of the slide (NAV1): -FONDATION_PAGER_PROGRESS 0.4 holds the list part way in.
            if listOpen, let v = UserDefaults.standard.string(forKey: "FONDATION_PAGER_PROGRESS"), let d = Double(v) {
                progress = CGFloat(min(max(d, 0), 1))
                dragging = true
                resting = false
            }
            #endif
            tabBar.apply(progress, width: tabBar.width, fade: reduceMotion, animated: false)
        }
        .onDisappear { tabBar.release() }
        .onChange(of: listOpen) { _, open in
            // A swipe already slid there (and set the path): no second slide.
            guard !dragging, progress != (open ? 1 : 0) else { return }
            if open { onListOpened() }
            move(to: open ? 1 : 0)
        }
        .onChange(of: reduceMotion) { _, _ in tabBar.apply(progress, width: tabBar.width, fade: reduceMotion, animated: false) }
    }

    private func homePage(width: CGFloat) -> some View {
        home(homePath)
            // The tab bar's part of the safe area is the list's, never the new chat's.
            .safeAreaPadding(.bottom, tabBar.windowBottom)
            .ignoresSafeArea(.container, edges: .bottom)
            .offset(x: reduceMotion ? 0 : progress * width * 0.22)
            .overlay {
                // The new chat dims a little under the incoming page.
                Color.black.opacity(0.12 * progress).ignoresSafeArea().allowsHitTesting(false)
            }
            .accessibilityHidden(progress > 0.5)
            // Fully covered and at rest: drawn at zero opacity, so neither VoiceOver nor the audit finds
            // the new chat's texts under the list (its state stays alive).
            .opacity(progress >= 1 && resting ? 0 : 1)
            .overlay(alignment: .leading) {
                if !listOpen && path.isEmpty { openEdge(width: width) }
            }
    }

    private func listPage(width: CGFloat) -> some View {
        let hidden = progress <= 0 && resting && !listOpen
        return list(listPath)
            .background(alignment: .trailing) {
                // A soft edge on the new chat while the list moves (a gradient, not a shadow: no
                // offscreen pass at every frame).
                LinearGradient(colors: [.black.opacity(0.22), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 18)
                    .offset(x: 18)
                    .opacity(progress > 0 && progress < 1 && !reduceMotion ? 1 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            .offset(x: reduceMotion ? 0 : -(1 - progress) * width)
            .opacity(reduceMotion ? progress : (hidden ? 0 : 1))
            .overlay(alignment: .trailing) {
                if listOpen && path.count == 1 { closeEdge(width: width) }
            }
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
            .accessibilityAction(.escape) { close() }
            .zIndex(1)
    }

    /// Slides to `target` with the interruptible spring, the tab bar with it.
    private func move(to target: CGFloat) {
        slide += 1
        let current = slide
        resting = false
        tabBar.apply(target, width: tabBar.width, fade: reduceMotion, animated: true)
        withAnimation(spring, completionCriteria: .logicallyComplete) { progress = target } completion: {
            guard slide == current else { return }
            resting = true
            if target == 0 { onListClosed() }
        }
    }

    /// Follows the finger, no animation.
    private func track(_ value: CGFloat) {
        dragging = true
        resting = false
        progress = value
        tabBar.apply(value, width: tabBar.width, fade: reduceMotion, animated: false)
    }

    private func close() {
        move(to: 0)
        path = []
    }

    /// Left edge of the new chat: pull the list in.
    private func openEdge(width: CGFloat) -> some View {
        Color.clear
            .frame(width: 20)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { v in
                    guard v.translation.width > 0 else { return }
                    track(min(1, v.translation.width / width))
                }
                .onEnded { v in
                    let open = v.predictedEndTranslation.width > width * 0.45 || progress > 0.5
                    move(to: open ? 1 : 0)
                    dragging = false
                    if open { path = [.chatsList]; onListOpened() }
                })
            .accessibilityHidden(true)
    }

    /// Right side of the list: swipe right to left to slide it back to the new chat. A strip, so the
    /// rows keep their own swipe actions.
    /// The strip starts under the header: over it, it took the taps of the header's trailing round
    /// buttons (New chat, the search's Close), which did nothing on their right half (BT1). It is
    /// also narrower than the rows' trailing margin, so a trailing row button keeps its whole target.
    private func closeEdge(width: CGFloat) -> some View {
        Color.clear
            .frame(width: 16)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .padding(.top, 150)
            .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { v in
                    guard v.translation.width < 0 else { return }
                    track(max(0, 1 + v.translation.width / width))
                }
                .onEnded { v in
                    let close = -v.predictedEndTranslation.width > width * 0.45 || progress < 0.5
                    move(to: close ? 0 : 1)
                    dragging = false
                    if close { path = [] }
                })
            .accessibilityHidden(true)
    }
}
