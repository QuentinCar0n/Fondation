import AppKit
import FondationKit
import SwiftUI

// ── Toasts globaux ──

@MainActor
@Observable
final class ToastCenter {
    static let shared = ToastCenter()

    enum Kind { case info, success, warning, error, loading }

    struct Action {
        let title: String
        let run: () -> Void
    }

    struct Toast: Identifiable {
        let id = UUID()
        var kind: Kind
        var title: String
        var description: String?
        var action: Action?
        var secondary: Action?
        /// Actions supplémentaires à gauche.
        var extra: [Action] = []
        /// Contenu repliable ("Show requests" / "Hide requests").
        var expandable: [String] = []
        var expandLabels: (String, String) = ("Show requests", "Hide requests")
        /// nil = reste affiché jusqu'à fermeture (timeout 0).
        var duration: TimeInterval? = 5
        /// [notices] Same toast shown again while visible: counted here instead of stacking a copy.
        var repeats = 1
        var shownAt = Date()
    }

    private(set) var toasts: [Toast] = []

    @discardableResult
    func show(_ kind: Kind, _ title: String, description: String? = nil, action: Action? = nil, secondary: Action? = nil,
              expandable: [String] = [], duration: TimeInterval? = 5) -> UUID {
        // `thrownErrorMessage(error) ?? "An unexpected error occurred."` : une erreur sans message
        // (localizedDescription vide) garde une explication au lieu d'un toast muet.
        let description = kind == .error && description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
            ? "An unexpected error occurred." : description
        // [notices] Dedupe: the same toast already on screen gets a count and a fresh timer.
        if kind != .loading,
           let i = toasts.firstIndex(where: { $0.kind == kind && $0.title == title && $0.description == description }) {
            toasts[i].repeats += 1
            toasts[i].shownAt = Date()
            scheduleDismiss(toasts[i])
            return toasts[i].id
        }
        let t = Toast(kind: kind, title: title, description: description, action: action, secondary: secondary,
                      expandable: expandable, duration: duration)
        toasts.append(t)
        if toasts.count > 4 { toasts.removeFirst(toasts.count - 4) }
        scheduleDismiss(t)
        return t.id
    }

    private func scheduleDismiss(_ t: Toast) {
        guard let d = t.duration else { return }
        let id = t.id
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
            // A repeat restarted the timer: only the latest one closes the toast.
            guard let self, let cur = self.toasts.first(where: { $0.id == id }),
                  Date().timeIntervalSince(cur.shownAt) >= d - 0.05 else { return }
            self.dismiss(id)
        }
    }

    func update(_ id: UUID, _ change: (inout Toast) -> Void) {
        guard let i = toasts.firstIndex(where: { $0.id == id }) else { return }
        change(&toasts[i])
    }

    func dismiss(_ id: UUID) { toasts.removeAll { $0.id == id } }
    func contains(_ id: UUID?) -> Bool { id.map { i in toasts.contains { $0.id == i } } ?? false }
}

/// Copie avec toast d'erreur ("Could not copy …") si le presse-papiers refuse.
@MainActor
@discardableResult
func shellCopy(_ text: String, what: String = "") -> Bool {
    NSPasteboard.general.clearContents()
    let ok = NSPasteboard.general.setString(text, forType: .string)
    if !ok || ProcessInfo.processInfo.environment["FONDATION_FAIL_COPY"] == "1" {
        ToastCenter.shared.show(.error, what.isEmpty ? "Could not copy" : "Could not copy \(what)",
                                description: "An error occurred while copying.")
        return false
    }
    return true
}

struct ToastHost: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var center: ToastCenter = .shared

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            // [notices] NoticeCenter banners when no composer is on screen (no thread open).
            NoticeBannerHost(placement: .fallback)
                .frame(width: 356)
            ForEach(center.toasts) { t in
                ToastCard(toast: t) { center.dismiss(t.id) }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.trailing, 16)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .animation(.easeOut(duration: 0.18), value: center.toasts.map(\.id))
        // Retry or Open as Chat on a sub-agent's card that did not happen (#12).
        .onReceive(NotificationCenter.default.publisher(for: .fondationSubagentActionFailed)) { note in
            guard let failure = note.object as? ActionFailure else { return }
            center.show(.error, failure.title, description: failure.message, duration: 10)
        }
    }
}

private struct ToastCard: View {
    @Environment(\.colorScheme) private var scheme
    let toast: ToastCenter.Toast
    let onClose: () -> Void
    @State private var expanded = false

    private var tint: Color {
        switch toast.kind {
        case .success: return FStyle.done
        case .warning: return FondationPalette.amber
        case .error: return FStyle.removed
        case .info, .loading: return FStyle.fgMuted(scheme)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Group {
                    switch toast.kind {
                    case .loading: ProgressView().controlSize(.small)
                    case .success: Image(systemName: "checkmark.circle.fill")
                    case .warning: Image(systemName: "exclamationmark.triangle.fill")
                    case .error: Image(systemName: "xmark.octagon.fill")
                    case .info: Image(systemName: "info.circle.fill")
                    }
                }
                .textFont(13).foregroundStyle(tint).frame(width: 16, height: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(toast.repeats > 1 ? "\(toast.title) (\(toast.repeats))" : toast.title)
                        .textFont(13, weight: .medium).foregroundStyle(FStyle.textStrong(scheme))
                    if let d = toast.description {
                        Text(d).textFont(12).foregroundStyle(FStyle.fgMuted(scheme)).fixedSize(horizontal: false, vertical: true)
                    }
                    if !toast.expandable.isEmpty {
                        Button(expanded ? toast.expandLabels.1 : toast.expandLabels.0) { expanded.toggle() }
                            .buttonStyle(.plain).textFont(12, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                        if expanded {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(toast.expandable, id: \.self) { Text($0).textFont(11, design: .monospaced) }
                            }
                            .foregroundStyle(FStyle.fgMuted(scheme))
                        }
                    }
                }
                Spacer(minLength: 4)
                Button(action: onClose) {
                    Image(systemName: "xmark").glyphFont(9, weight: .semibold).foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Close toast").accessibilityLabel("Close toast")
            }
            if toast.action != nil || toast.secondary != nil || !toast.extra.isEmpty {
                HStack(spacing: 6) {
                    Spacer()
                    ForEach(Array(toast.extra.enumerated()), id: \.offset) { _, x in
                        SidebarDialogButton(title: x.title) { x.run(); onClose() }
                    }
                    if let s = toast.secondary {
                        SidebarDialogButton(title: s.title) { s.run(); onClose() }
                    }
                    if let a = toast.action {
                        SidebarDialogButton(title: a.title, primary: true) { a.run(); onClose() }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 356, alignment: .leading)
        .fPopoverChrome(radius: 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Toast: \(toast.title)")
    }
}

// ── Quit hold overlay ──

@MainActor
@Observable
final class QuitGuard {
    static let shared = QuitGuard()
    /// "hold" pendant l'appui, "again" après relâchement ; nil = caché.
    var hint: String?
    private var armedUntil: Date?
    private var holdTimer: Timer?
    private var flagsMonitor: Any?

    /// Premier ⌘Q : affiche l'aide et arme ; second ⌘Q en moins de 1,5 s, ou maintien 0,8 s : quitte.
    func request() {
        if let t = armedUntil, t > Date() { NSApp.terminate(nil); return }
        armedUntil = Date().addingTimeInterval(1.5)
        hint = "hold"
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { _ in
            MainActor.assumeIsolated {
                if NSEvent.modifierFlags.contains(.command), CGEventSource.keyState(.combinedSessionState, key: 12) { NSApp.terminate(nil) }
            }
        }
        if flagsMonitor == nil {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp]) { [weak self] e in
                if e.keyCode == 12 { MainActor.assumeIsolated { if self?.hint == "hold" { self?.hint = "again" } } }
                return e
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, let t = self.armedUntil, t <= Date() else { return }
            self.hint = nil; self.armedUntil = nil
        }
    }
}

struct QuitHoldOverlay: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var guardState: QuitGuard = .shared
    var body: some View {
        GeometryReader { geo in
            if let h = guardState.hint {
                Text(h == "hold" ? "Hold ⌘Q or press twice to quit" : "Press ⌘Q again to quit")
                    .textFont(14, weight: .medium)
                    .foregroundStyle(FStyle.canvas(scheme))
                    .padding(.horizontal, 32).padding(.vertical, 12)
                    .background(FStyle.fg(scheme).opacity(0.95), in: Capsule())
                    .frame(maxWidth: .infinity)
                    .padding(.top, geo.size.height * 0.22)
                    .accessibilityLabel(h == "hold" ? "Hold ⌘Q or press twice to quit" : "Press ⌘Q again to quit")
            }
        }
        .allowsHitTesting(false)
    }
}

/// "Some requests are slow" : sonde périodique du daemon, toast persistant avec la liste des requêtes lentes.
/// `FONDATION_SLOW_MS` abaisse le seuil (2000 ms par défaut), utile pour la preuve.
@MainActor
final class SlowRequestWatch {
    static let shared = SlowRequestWatch()
    private var timer: Timer?
    private var toastId: UUID?
    private let threshold = Double(ProcessInfo.processInfo.environment["FONDATION_SLOW_MS"] ?? "") ?? 2000
    private var busyToastId: UUID?
    /// Au-delà, la requête est abandonnée et le serveur jugé trop occupé (`FONDATION_BUSY_TIMEOUT_S` pour la preuve).
    private static let busyTimeout = Double(ProcessInfo.processInfo.environment["FONDATION_BUSY_TIMEOUT_S"] ?? "") ?? 10

    private static func hostLabel(_ base: URL) -> String {
        guard let h = base.host, !["127.0.0.1", "localhost", "::1"].contains(h) else { return Host.current().localizedName ?? "this Mac" }
        return h
    }

    func start(base: @escaping () -> URL) {
        guard timer == nil else { return }
        // Probe only while the app is frontmost: in the background nobody sees the toast, and
        // the two GETs every 20 s were a third of the app's idle traffic.
        let probe = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard NSApp.isActive else { return }
                await self.check(base())
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: probe)
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in probe() }
    }

    private func check(_ base: URL) async {
        var slow: [String] = []
        var timedOut = false
        for path in ["api/health", "api/shell"] {
            let t0 = Date()
            var req = URLRequest(url: base.appendingPathComponent(path))
            req.timeoutInterval = Self.busyTimeout
            do { _ = try await DaemonClient.shared.data(for: req) } catch let e as URLError where e.code == .timedOut { timedOut = true } catch {}
            let ms = Date().timeIntervalSince(t0) * 1000
            if ms >= threshold { slow.append(String(format: "GET /%@  %.0f ms", path, ms)) }
        }
        let center = ToastCenter.shared
        // Le serveur a reçu la requête mais n'a pas répondu à temps (pas une coupure : la connexion tient).
        if timedOut {
            if !center.contains(busyToastId) {
                busyToastId = center.show(.warning, "Fondation on \(Self.hostLabel(base)) was too busy to answer.",
                                          description: "Its requests are taking longer than \(Int(Self.busyTimeout)) seconds.", expandable: slow)
            }
        } else if let id = busyToastId {
            center.dismiss(id); busyToastId = nil
        }
        if slow.isEmpty || timedOut {
            if let id = toastId { center.dismiss(id); toastId = nil }
        } else if center.contains(toastId), let id = toastId {
            center.update(id) { $0.expandable = slow }
        } else {
            toastId = center.show(.warning, "Some requests are slow", description: "The server is taking longer than usual to answer.",
                                  expandable: slow, duration: nil)
        }
    }
}
