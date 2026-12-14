import FondationKit
import Observation
import SwiftUI

// [threads-B] T3 ThreadRouteScreen.tsx fallbacks for a pushed thread that cannot open yet:
// - ThreadUnavailableScreen: "Environment not added" / "Add it to open this thread." (Add environment),
//   "Client not supported" / "Use compatible versions of the app and server to connect." (Connections),
//   "<environment> is switched off" / "Turn it on to open this thread." (Turn on, Connections),
//   "Thread not found" / "It may be deleted or not on <environment>." (Reconnect, Connections);
// - ThreadConnectionWaitScreen: "Connecting to <>" / "Can't reach <>", "The thread opens once it
//   connects." (Retrying… / Retry, Connections).
// Every message sits in a 256 pt column under an app bar "Thread" with the environment as subtitle.
// A thread route keeps the environment it was opened on (T3 route param environmentId): Fondation
// records it per thread, and the launch default FONDATION_THREAD_ENV sets it for FONDATION_THREAD.
// Fondation connects to one environment at a time, so a saved environment other than the active one
// is "Off" in Connections (MobileEnvironmentRow) and switched off here.
@MainActor @Observable
final class MobileThreadBRouteState {
    static let shared = MobileThreadBRouteState()
    /// Highest daemon protocol this client speaks (fondation-protocol PROTOCOL_VERSION).
    static let supportedProtocol: UInt16 = 2
    var notFound: Set<String> = []
    private(set) var environments: [String: String] = [:]
    private let key = "fondation.mobile.threadEnvironments"

    private init() {
        environments = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        let d = UserDefaults.standard
        if let t = d.string(forKey: "FONDATION_THREAD") ?? ProcessInfo.processInfo.environment["FONDATION_THREAD"],
           let env = d.string(forKey: "FONDATION_THREAD_ENV") ?? ProcessInfo.processInfo.environment["FONDATION_THREAD_ENV"] {
            environments[t] = env
        }
    }

    /// Environment URL a thread route belongs to; the first open on a connected environment records it.
    func environment(for threadId: String, store: FondationStoreViewModel) -> String {
        if let e = environments[threadId] { return e }
        let current = store.baseURL.absoluteString
        if store.isConnected { remember(threadId, current) }
        return current
    }

    func remember(_ threadId: String, _ url: String) {
        guard environments[threadId] != url else { return }
        environments[threadId] = url
        UserDefaults.standard.set(environments, forKey: key)
    }

    /// Same environment whatever the trailing slash ("http://host:1/" and "http://host:1").
    static func same(_ a: String, _ b: String) -> Bool {
        func trim(_ s: String) -> String { s.hasSuffix("/") ? String(s.dropLast()) : s }
        return trim(a) == trim(b)
    }

    enum Reason: Equatable {
        case unknownEnvironment
        case unsupported(String)
        case switchedOff(String, url: String)
        case notFound(String)
        case waiting(String, connecting: Bool)
    }

    /// nil: the thread opens (or shows "Opening thread…" while its first page loads).
    func reason(threadId: String, store: FondationStoreViewModel) -> Reason? {
        let url = environment(for: threadId, store: store)
        // The connected daemon is always listed in Connections, so an environment a thread opened on is saved.
        if store.isConnected, !MobileEnvironmentStore.shared.saved.contains(where: { Self.same($0.url, store.baseURL.absoluteString) }) {
            MobileEnvironmentStore.shared.syncCurrent(url: store.baseURL, label: store.shell?.environment.name)
        }
        let saved = MobileEnvironmentStore.shared.saved
        let current = store.baseURL.absoluteString
        if Self.same(url, current) == false {
            guard let env = saved.first(where: { Self.same($0.url, url) }) else { return .unknownEnvironment }
            return .switchedOff(env.label, url: url)
        }
        let label = store.environmentLabel
        if let v = store.shell?.environment.protocolVersion, store.isConnected, v > Self.supportedProtocol {
            return .unsupported(label)
        }
        if notFound.contains(threadId) { return .notFound(label) }
        let phase = MobileConnectionPhase.of(store)
        if phase != .connected, store.currentPage?.thread.id != threadId {
            return .waiting(label, connecting: phase != .unavailable)
        }
        return nil
    }
}

struct MobileThreadBUnavailableScreen: View {
    let store: FondationStoreViewModel
    let threadId: String
    let reason: MobileThreadBRouteState.Reason
    @State private var busy = false

    var body: some View {
        Group {
            switch reason {
            case .unknownEnvironment:
                message(title: "Environment not added", detail: "Add it to open this thread.") {
                    button("Add environment", primary: true) { MobileScreens.push(.environments) }
                }
            case .unsupported:
                message(title: "Client not supported", detail: "Use compatible versions of the app and server to connect.") {
                    button("Connections", primary: true) { MobileScreens.push(.environments) }
                }
            case .switchedOff(let env, let url):
                message(title: "\(env) is switched off", detail: "Turn it on to open this thread.") {
                    button("Turn on", primary: true) { if let u = URL(string: url) { store.reconnect(to: u) } }
                    button("Connections", primary: false) { MobileScreens.push(.environments) }
                }
            case .notFound(let env):
                message(title: "Thread not found", detail: "It may be deleted or not on \(env).") {
                    button("Reconnect", primary: true, busy: busy) {
                        busy = true
                        MobileThreadBRouteState.shared.notFound.remove(threadId)
                        Task { @MainActor in await store.loadThread(threadId, includeDiff: false); busy = false }
                    }
                    button("Connections", primary: false) { MobileScreens.push(.environments) }
                }
            case .waiting(let env, let connecting):
                message(title: connecting ? "Connecting to \(env)" : "Can't reach \(env)",
                        detail: "The thread opens once it connects.") {
                    button(connecting ? "Retrying…" : "Retry", primary: true, busy: connecting) { store.retryConnectionNow() }
                    button("Connections", primary: false) { MobileScreens.push(.environments) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3M.screen)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text("Thread").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.fg)
                    if let sub = subtitle {
                        Text(sub).font(.system(size: 12)).foregroundStyle(T3M.muted)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var subtitle: String? {
        switch reason {
        case .unknownEnvironment: nil
        case .unsupported(let e), .notFound(let e), .switchedOff(let e, _), .waiting(let e, _): e
        }
    }

    private func message<B: View>(title: String, detail: String, @ViewBuilder buttons: () -> B) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                Text(title).font(.system(size: 20, weight: .bold)).foregroundStyle(T3M.fg)
                    .multilineTextAlignment(.center)
                Text(detail).font(.system(size: 17)).foregroundStyle(T3M.muted)
                    .multilineTextAlignment(.center).padding(.top, 6)
                HStack(spacing: 8) { buttons() }.padding(.top, 24)
            }
            .frame(width: 256)
            .padding(.bottom, 96)
            .frame(maxWidth: .infinity, minHeight: 560)
        }
    }

    private func button(_ label: String, primary: Bool, busy: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.mini).tint(primary ? .black : T3M.fg) }
                Text(label).font(.system(size: 13, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(primary ? Color.black : T3M.fg)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Capsule().fill(primary ? Color.white : Color.clear))
            .overlay(Capsule().stroke(primary ? Color.clear : T3M.fg.opacity(0.15), lineWidth: 1))
            .opacity(busy ? 0.55 : 1)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// [threads-B] T3 ThreadCreationFailedCard.tsx: "Could not start task" (danger, small caps), the reason,
/// "Your prompt was kept in the project draft." and the primary button "Edit task".
struct MobileThreadBCreationFailedCard: View {
    let reason: String
    let onEditTask: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Could not start task".uppercased()).font(.system(size: 11, weight: .bold)).kerning(1.1)
                .foregroundStyle(T3M.danger)
                .accessibilityLabel("Could not start task")
            Text(reason).font(.system(size: 14)).foregroundStyle(T3M.fg.opacity(0.8))
            Text("Your prompt was kept in the project draft.").font(.system(size: 12)).foregroundStyle(T3M.fg.opacity(0.8))
            Button(action: onEditTask) {
                Text("Edit task").font(.system(size: 14, weight: .semibold)).foregroundStyle(.black)
                    .padding(.horizontal, 14).frame(minHeight: 36).background(Capsule().fill(Color.white))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3M.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(T3M.border, lineWidth: 1))
    }
}
