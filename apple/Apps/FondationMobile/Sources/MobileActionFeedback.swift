import SwiftUI
import UIKit
import FondationKit

// One vocabulary for "what just happened": a toast that can carry Undo or Try again, a haptic
// that respects the Haptics setting, and a copy that says it copied. Shown in its own window,
// so it reads the same above a sheet, a full-screen cover or the tab bar.

// MARK: - Haptics

/// The app's haptic vocabulary, from the lightest to the strongest. Every haptic goes through it,
/// so the "Haptics" switch in Settings turns them all off.
@MainActor
enum Haptics {
    static let settingKey = "fondation.mobile.haptics"

    /// On unless the user turned haptics off in Settings.
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }

    /// A frequent gesture: a chip, a toggle, a row tap.
    static func tap() { impact(.light) }
    /// Moving between choices: a tab, a picker, a segment.
    static func select() {
        guard enabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
    /// A firm action the user means: send, stop, approve.
    static func confirm() { impact(.medium) }
    static func success() { notify(.success) }
    static func warning() { notify(.warning) }
    static func error() { notify(.error) }

    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard enabled else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }

    private static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard enabled else { return }
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
    }
}

// MARK: - Toast

struct MobileToast: Identifiable, Equatable {
    enum Kind: Equatable { case info, success, failure }
    struct Action {
        let label: String
        let run: @MainActor () -> Void
    }

    let id = UUID()
    let kind: Kind
    let title: String
    var message: String?
    var action: Action?
    var duration: Duration

    static func == (lhs: MobileToast, rhs: MobileToast) -> Bool { lhs.id == rhs.id }

    var symbol: String {
        switch kind {
        case .info: return "info.circle"
        case .success: return "checkmark.circle"
        case .failure: return "exclamationmark.triangle"
        }
    }
}

/// Shows one toast at a time, above everything, and fires the haptic that goes with it.
@MainActor @Observable
final class MobileToastCenter {
    static let shared = MobileToastCenter()

    private(set) var current: MobileToast?
    @ObservationIgnored private var window: MobileToastWindow?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored var onDismiss: ((MobileToast) -> Void)?

    /// A short confirmation: "Copied", "Saved", "Archived 3 chats".
    func success(_ title: String, action: MobileToast.Action? = nil) {
        show(MobileToast(kind: .success, title: title, action: action, duration: .seconds(action == nil ? 2 : 5)))
    }

    func info(_ title: String, message: String? = nil, action: MobileToast.Action? = nil) {
        show(MobileToast(kind: .info, title: title, message: message, action: action, duration: .seconds(action == nil ? 3 : 5)))
    }

    /// Something did not happen: what, what to check, and Try again when it can be retried.
    func failure(_ title: String, message: String? = nil, action: MobileToast.Action? = nil) {
        show(MobileToast(kind: .failure, title: title, message: message, action: action, duration: .seconds(8)))
    }

    func show(_ toast: MobileToast) {
        switch toast.kind {
        case .success: Haptics.success()
        case .failure: Haptics.error()
        case .info: break
        }
        installWindowIfNeeded()
        withAnimation(MobileMotion.pick(UIAccessibility.isReduceMotionEnabled, MobileMotion.spring)) { current = toast }
        UIAccessibility.post(notification: .announcement, argument: [toast.title, toast.message].compactMap { $0 }.joined(separator: ". "))
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: toast.duration)
            guard !Task.isCancelled else { return }
            self?.dismiss(toast.id)
        }
    }

    func dismiss(_ id: UUID? = nil) {
        guard let toast = current, id == nil || toast.id == id else { return }
        withAnimation(MobileMotion.fade) { current = nil }
        onDismiss?(toast)
    }

    func runAction() {
        guard let toast = current, let action = toast.action else { return }
        hideTask?.cancel()
        withAnimation(MobileMotion.fade) { current = nil }
        Haptics.tap()
        action.run()
    }

    private func installWindowIfNeeded() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        let window = MobileToastWindow(windowScene: scene)
        let host = UIHostingController(rootView: MobileToastOverlay(center: self))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.isHidden = false
        self.window = window
    }
}

/// Lets every touch outside the toast reach the app below.
private final class MobileToastWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event), let root = rootViewController?.view else { return nil }
        return hit == root ? nil : hit
    }
}

private struct MobileToastOverlay: View {
    let center: MobileToastCenter

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if let toast = center.current {
                MobileToastView(toast: toast, onAction: { center.runAction() }, onClose: { center.dismiss(toast.id) })
                    .id(toast.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 96)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }
}

struct MobileToastView: View {
    let toast: MobileToast
    let onAction: () -> Void
    let onClose: () -> Void

    private var tint: Color {
        switch toast.kind {
        case .info: return T3M.muted
        case .success: return T3M.primary
        case .failure: return T3M.danger
        }
    }

    var body: some View {
        HStack(alignment: toast.message == nil ? .center : .top, spacing: 12) {
            Image(systemName: toast.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .symbolEffect(.bounce, options: .nonRepeating, value: toast.id)
            VStack(alignment: .leading, spacing: 2) {
                Text(toast.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(T3M.fg)
                if let message = toast.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let action = toast.action {
                Button(action.label, action: onAction)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(T3M.primary)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
            } else if toast.kind == .failure {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3M.muted)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, toast.action == nil && toast.kind != .failure ? 16 : 8)
        .padding(.vertical, toast.message == nil ? 4 : 10)
        .frame(minHeight: 48)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        .padding(.horizontal, 16)
        .gesture(DragGesture(minimumDistance: 12).onEnded { if $0.translation.height > 20 { onClose() } })
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Store failures

/// Shows the thread actions the daemon refused or never got (`store.actionFailure`) as a toast
/// with Try again, wherever the user is.
struct MobileActionFailureObserver: ViewModifier {
    let store: FondationStoreViewModel

    func body(content: Content) -> some View {
        content.onChange(of: store.actionFailure?.id) { _, _ in
            guard let failure = store.actionFailure else { return }
            let retry: MobileToast.Action? = failure.canRetry
                ? MobileToast.Action(label: "Try again") { Task { await store.retryFailedAction() } }
                : nil
            MobileToastCenter.shared.failure(failure.title, message: failure.message, action: retry)
            MobileToastCenter.shared.onDismiss = { _ in
                if store.actionFailure?.id == failure.id { store.dismissActionFailure() }
            }
        }
    }
}

extension View {
    func mobileActionFailures(_ store: FondationStoreViewModel) -> some View {
        modifier(MobileActionFailureObserver(store: store))
    }
}

// MARK: - Copy

/// [ios-parity2] Copie vérifiée : relit le presse-papiers et signale un échec (T3 Dialog.alert après copy).
enum MobileCopy {
    @MainActor @discardableResult
    static func copy(_ value: String, failureTitle: String, retry: String) -> Bool {
        if !MobileThreadB2Test.on("copy-fail") { UIPasteboard.general.string = value }
        let ok = !MobileThreadB2Test.on("copy-fail") && UIPasteboard.general.string == value
        if ok { MobileToastCenter.shared.success("Copied") } else { MobileThreadPRLinks.alert(failureTitle, retry) }
        return ok
    }

    /// A copy with no failure path of its own: says "Copied" (or what was copied) and fires the haptic.
    @MainActor
    static func copy(_ value: String, confirmation: String = "Copied") {
        UIPasteboard.general.string = value
        MobileToastCenter.shared.success(confirmation)
    }
}

extension FondationStoreViewModel {
    /// Try again from an error banner: reloads the shell and the open thread.
    func retryAfterError() async {
        lastError = nil
        await refreshShell()
        if let tid = selectedThreadId { await loadThread(tid, includeDiff: false) }
    }
}
