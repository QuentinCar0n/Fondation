import FondationKit
import FondationJumpspace
import SwiftUI
import UIKit

// iPhone chats list (home redesign, 2026-12-19): a page pushed from the account button of the new chat.
// Its header has Settings and Notifications on the left, the account in the middle and an arrow back to
// the new chat (MobileChatsLanding.swift). Bots, Health, the Mac screen, Archived chats and Search are
// rows at its top; Select chats and recent searches sit in the menu of the "Recent" header. The iPad
// sidebar keeps its own header.

/// Section title of the chats list: one style for every group (15 pt semibold, secondary, sentence case).
struct MobileSectionTitleStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.scaled(FMetrics.headerSize, weight: .semibold))
            .foregroundStyle(MStyle.muted)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Hosts of the iPhone full list page: the Mac screen state and its full-screen view (the Mac screen
/// row opens it), as the old More menu did.
struct MobileChatsPageHost: ViewModifier {
    let enabled: Bool
    @Bindable var store: FondationStoreViewModel

    func body(content: Content) -> some View {
        // iPhone page: the connection chip under the header (MobileConnectionStatus.swift).
        if enabled { content.modifier(MobileRemoteDesktopHost(store: store)).mobileConnectionStatus(store) } else { content }
    }
}

/// Keeps the Mac screen state fresh (every 30 s and on return) and hosts its full-screen view,
/// as the header button did before it moved into the menu.
struct MobileRemoteDesktopHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var model = MobileRemoteDesktop.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task(id: store.baseURL) {
                while !Task.isCancelled {
                    await model.reload(store)
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await model.reload(store) } }
            }
            .fullScreenCover(isPresented: $model.open, onDismiss: { Task { await model.reload(store) } }) {
                RemoteDesktopView(store: store) { model.open = false }.accessibilityIdentifier("fd.jumpspace.view")
            }
    }
}

// MARK: - Usage refresh

/// Reads the limits every two minutes while connected, so the Usage screen opens on fresh figures.
/// The Usage tab carries no badge: a system badge is always red, too loud for a plain percentage.
struct MobileUsageBadgeRefresh: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    /// iPhone only: the iPad sidebar keeps its ring, which reads the limits itself.
    let enabled: Bool

    func body(content: Content) -> some View {
        content.task(id: "\(store.baseURL.absoluteString)-\(store.isConnected)-\(enabled)") {
            guard enabled else { return }
            let usage = MobileUsageStore.shared
            usage.attach(store.baseURL)
            guard store.isConnected else { return }
            while !Task.isCancelled {
                await usage.refresh(store.baseURL)
                try? await Task.sleep(for: .seconds(120))
            }
        }
    }
}

// MARK: - Search

/// Search of the chats list. iPhone: the field always sits under the title and hides on scroll
/// (pull down to reveal, as in Mail), so the header needs no magnifier. iPad: the field shows
/// once the magnifier is tapped (mobileSearch).
struct MobileChatsSearch: ViewModifier {
    let phone: Bool
    @Binding var query: String
    @Binding var searching: Bool
    let prompt: String
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if phone {
            // Accessibility sizes: the taller bar came up half folded, and a folding bar hides its text.
            content.searchable(text: $query, isPresented: $searching,
                               placement: .navigationBarDrawer(displayMode: typeSize.isAccessibilitySize ? .always : .automatic),
                               prompt: prompt)
        } else {
            content.mobileSearch(text: $query, isPresented: $searching, prompt: prompt)
        }
    }
}
