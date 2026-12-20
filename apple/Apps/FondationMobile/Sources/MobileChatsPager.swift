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
    @ViewBuilder let home: (Binding<[MobileRoute]>) -> Home
    @ViewBuilder let list: (Binding<[MobileRoute]>) -> List

    /// 0: new chat, 1: list fully in.
    @State private var progress: CGFloat = 0
    @State private var dragging = false
    @State private var dragStart: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(enabled: Bool, path: Binding<[MobileRoute]>, onListOpened: @escaping () -> Void = {},
         @ViewBuilder home: @escaping (Binding<[MobileRoute]>) -> Home,
         @ViewBuilder list: @escaping (Binding<[MobileRoute]>) -> List) {
        self.enabled = enabled
        _path = path
        self.onListOpened = onListOpened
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

    private var spring: Animation { reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.38, dampingFraction: 0.9) }

    private var pager: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                home(homePath)
                    .offset(x: reduceMotion ? 0 : progress * width * 0.22)
                    .overlay {
                        // The new chat dims a little under the incoming page.
                        Color.black.opacity(0.12 * progress).ignoresSafeArea().allowsHitTesting(false)
                    }
                    .accessibilityHidden(progress > 0.5)
                    // Fully covered: drawn at zero opacity, so neither VoiceOver nor the audit finds the
                    // new chat's texts under the list (its state stays alive).
                    .opacity(progress >= 1 && !dragging ? 0 : 1)
                    .overlay(alignment: .leading) {
                        if !listOpen && path.isEmpty { openEdge(width: width) }
                    }
                if listOpen || progress > 0 {
                    list(listPath)
                        .offset(x: reduceMotion ? 0 : -(1 - progress) * width)
                        .opacity(reduceMotion ? progress : 1)
                        .shadow(color: .black.opacity(progress > 0 && progress < 1 ? 0.18 : 0), radius: 16)
                        .overlay(alignment: .trailing) {
                            if listOpen && path.count == 1 { closeEdge(width: width) }
                        }
                        .accessibilityAction(.escape) { close() }
                        .zIndex(1)
                }
            }
        }
        .onAppear {
            progress = listOpen ? 1 : 0
            #if DEBUG
            // Captures of the slide (NAV1): -FONDATION_PAGER_PROGRESS 0.4 holds the list part way in.
            if listOpen, let v = UserDefaults.standard.string(forKey: "FONDATION_PAGER_PROGRESS"), let d = Double(v) {
                progress = CGFloat(min(max(d, 0), 1))
                dragging = true
            }
            #endif
        }
        .onChange(of: listOpen) { _, open in
            guard !dragging else { return }
            if open { onListOpened() }
            withAnimation(spring) { progress = open ? 1 : 0 }
        }
    }

    private func close() {
        withAnimation(spring) { progress = 0 }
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
                    dragging = true
                    progress = min(1, v.translation.width / width)
                }
                .onEnded { v in
                    let open = v.predictedEndTranslation.width > width * 0.45 || progress > 0.5
                    withAnimation(spring) { progress = open ? 1 : 0 }
                    dragging = false
                    if open { path = [.chatsList]; onListOpened() }
                })
            .accessibilityHidden(true)
    }

    /// Right side of the list: swipe right to left to slide it back to the new chat. A strip, so the
    /// rows keep their own swipe actions.
    private func closeEdge(width: CGFloat) -> some View {
        Color.clear
            .frame(width: 28)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { v in
                    guard v.translation.width < 0 else { return }
                    dragging = true
                    progress = max(0, 1 + v.translation.width / width)
                }
                .onEnded { v in
                    let close = -v.predictedEndTranslation.width > width * 0.45 || progress < 0.5
                    withAnimation(spring) { progress = close ? 0 : 1 }
                    dragging = false
                    if close { path = [] }
                })
            .accessibilityHidden(true)
    }
}
