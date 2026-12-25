import FondationKit
import SwiftUI
import UIKit

// New chat screen (greeting and composer). Home redesign 2026-12-19: on iPhone it is the root of the
// Chats tab, with the account button top left (opens the full list, whose gear is the one door to
// Settings) and the recent chats above the composer. On iPad it fills the detail column next to the
// conversations sidebar, and its avatar opens the Settings tab.

// MARK: - Keyboard

/// Keyboard state of the full-screen phone home.
@Observable @MainActor final class MobileKeyboard {
    static let shared = MobileKeyboard()
    private(set) var visible = false
    private(set) var frame: CGRect = .zero

    /// The keyboard's own curve, measured on a recording: a spring without bounce. An ease-out over the
    /// duration UIKit announces left the composer behind the keyboard for a quarter of a second.
    nonisolated static let motion = Animation.spring(duration: 0.25, bounce: 0)

    /// The part of the page under the keyboard. A floating keyboard covers nothing.
    static func overlap(_ home: CGRect, keyboard: CGRect) -> CGFloat {
        guard keyboard.maxY >= home.maxY, keyboard.intersects(home) else { return 0 }
        return home.intersection(keyboard).height
    }

    /// Gives the keyboard back: the focused field anywhere in the window resigns (issue #24).
    static func dismiss() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private init() {
        let c = NotificationCenter.default
        c.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
            let screen = note.object as? UIScreen
            Self.afterUIKit { keyboard in
                // A keyboard that leaves ends below the screen: gone, in this one change.
                let gone = screen.map { frame.minY >= $0.bounds.maxY } ?? false
                keyboard.move(to: gone ? .zero : frame, animated: duration > 0)
            }
        }
        c.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { _ in
            Self.afterUIKit { $0.visible = true }
        }
        c.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { note in
            let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
            Self.afterUIKit { keyboard in
                keyboard.visible = false
                keyboard.move(to: .zero, animated: duration > 0)
            }
        }
    }

    /// UIKit posts these notifications inside its own animation of the keyboard. A page changed in there was animated
    /// twice on the way down: its field first leapt a whole keyboard too high. One turn later only `motion` moves it.
    nonisolated private static func afterUIKit(_ change: @escaping @MainActor (MobileKeyboard) -> Void) {
        DispatchQueue.main.async { change(.shared) }
    }

    private func move(to new: CGRect, animated: Bool) {
        guard new != frame else { return }
        withAnimation(animated ? Self.motion : nil) { frame = new }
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
    var focusComposer: Binding<Bool> = .constant(false)
    /// A chat covers the home (MobileShellView.covered).
    var covered = false
    /// A chat is open or opens over the landing: the wordmark leaves the bar to the chat's title.
    var chatOnTop = false

    var body: some View {
        MobileShellView(store: store, voice: voice, embeddedProjectId: projectId, embedded: true, homeDraft: true, covered: covered,
                         landing: onOpenList != nil, onOpenRecent: onOpenThread, focusOnArrival: focusComposer)
            .mobileFadingHeader() // the app's one header (MobileFadingHeader.swift)
            .mobileConnectionStatus(store, newChat: true) // the connection chip under the header (MobileConnectionStatus.swift)
            .toolbar {
                if let onOpenList {
                    MobileLandingToolbar(onOpenList: onOpenList, hidden: chatOnTop)
                } else if showsAccount {
                    ToolbarItem(placement: .topBarTrailing) {
                        MobileSettingsAvatarButton()
                    }
                }
            }
    }
}

/// Wait for UIKit's actual navigation completion, including interactive transitions.
/// A departing screen cannot fire a delayed focus request over its successor.
struct MobileComposerArrival: UIViewControllerRepresentable {
    let focus: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.focus = focus
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) { controller.focus = focus }

    final class Controller: UIViewController {
        var focus: (() -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            focus?()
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
            Text(text).textFont(24, weight: .semibold).foregroundStyle(MStyle.fg)
            if menu {
                Image(systemName: "chevron.down").glyphFont(11, weight: .semibold).foregroundStyle(MStyle.muted)
            }
        }
        .fixedSize()
    }
}
