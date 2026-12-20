import FondationKit
import SwiftUI
import UIKit

// New chat screen (greeting and composer). Navigation flow 2026-12-19: on iPhone the chats list is the
// root of the Chats tab and this screen is pushed over it, from ✎ or from the list's ask bar; Back returns
// to the list. On iPad it fills the detail column next to the conversations sidebar. Settings has one
// door per device (the list's avatar on iPhone, the Settings tab on iPad): this screen's avatar, when
// shown, opens that same Settings.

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
    /// The account bubble top right (iPad detail). The iPhone list carries it, so the pushed screen does not.
    var showsAccount = true

    var body: some View {
        MobileShellView(store: store, voice: voice, embeddedProjectId: projectId, embedded: true, homeDraft: true)
            .toolbar {
                if showsAccount {
                    ToolbarItem(placement: .topBarTrailing) {
                        MobileSettingsAvatarButton()
                    }
                }
            }
    }
}

/// The account bubble that opens Settings: the one Settings of the device (sheet on iPhone, tab on iPad).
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
            Text(text).font(.scaled(24, weight: .regular, design: .serif)).foregroundStyle(T3M.fg)
            if menu {
                Image(systemName: "chevron.down").font(.scaled(11, weight: .semibold)).foregroundStyle(T3M.muted)
            }
        }
        .fixedSize()
    }
}
