import FondationKit
import SwiftUI
import UIKit

// New chat screen (greeting and composer). Home redesign 2026-12-19: on iPhone it is the root of the
// Chats tab, with the account button top left (opens the full list, whose gear is the one door to
// Settings) and the recent chats above the composer. On iPad it fills the detail column next to the
// conversations sidebar, and its avatar opens the Settings tab.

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

/// The new chat draft with the home chrome around it.
struct MobileHomeScreen: View {
    @Bindable var store: FondationStoreViewModel
    let voice: VoiceController
    let projectId: String?
    /// The account bubble top right (iPad detail).
    var showsAccount = true
    /// iPhone Chats root: the account button opens the full list, a recent row opens its chat.
    var onOpenList: (() -> Void)? = nil
    var onOpenThread: ((String) -> Void)? = nil

    var body: some View {
        MobileShellView(store: store, voice: voice, embeddedProjectId: projectId, embedded: true, homeDraft: true,
                        landing: onOpenList != nil, onOpenRecent: onOpenThread)
            .mobileFadingHeader() // the app's one header (MobileFadingHeader.swift)
            .mobileConnectionStatus(store) // the connection chip under the header (MobileConnectionStatus.swift)
            .toolbar {
                if let onOpenList {
                    MobileLandingToolbar(onOpenList: onOpenList)
                } else if showsAccount {
                    ToolbarItem(placement: .topBarTrailing) {
                        MobileSettingsAvatarButton()
                    }
                }
            }
    }
}

/// The account bubble that opens Settings (iPad: the Settings tab).
struct MobileSettingsAvatarButton: View {
    @State private var taps = 0
    var body: some View {
        Button {
            taps += 1
            MobileScreensIPadEvents.openSettings()
        } label: { MobileAccountBubble() }
            .accessibilityLabel("Settings")
            .accessibilityHint("Opens settings and your Fondation account.")
            .accessibilityIdentifier("fd.settings.open")
            .haptic(.tap, trigger: taps)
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
            Text(text).font(.scaled(24, weight: .regular, design: .serif)).foregroundStyle(MStyle.fg)
            if menu {
                Image(systemName: "chevron.down").font(.scaled(11, weight: .semibold)).foregroundStyle(MStyle.muted)
            }
        }
        .fixedSize()
    }
}
