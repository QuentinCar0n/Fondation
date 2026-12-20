import FondationKit
import Observation
import SwiftUI

// [threads-B] ThreadRouteScreen.tsx fallbacks for a pushed thread that cannot open yet:
// - ThreadUnavailableScreen: "Environment not added" / "Add it to open this thread." (Add environment),
//   "Client not supported" / "Use compatible versions of the app and server to connect." (Connections),
// "<Mac> is paused in Fondation" / "Resume it to open this thread." (Resume, Computers; "switched off"),
//   "Thread not found" / "It may be deleted or not on <environment>." (Reconnect, Connections);
// The ThreadConnectionWaitScreen ("Connecting to <>", "The thread opens once it connects.") is
// gone on purpose: a thread never waits for its environment. It opens at once on its cached
// transcript (ThreadPageCache) or a skeleton, with a non-blocking status pill above the composer
// (MobileThreadConnectionStatus) and an outbox for messages typed offline.
// Every message sits in a 256 pt column under an app bar "Thread" with the environment as subtitle.
// A thread route keeps the environment it was opened on: Fondation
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
        // Offline-first: not being connected never blocks the thread (see the header comment).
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
                    button("Add computer", primary: true) { MobileScreens.push(.environments) }
                }
            case .unsupported:
                message(title: "Client not supported", detail: "Use compatible versions of the app and server to connect.") {
                    button("Computers", primary: true) { MobileScreens.push(.environments) }
                }
            case .switchedOff(let env, let url):
                // Design review IOS-1: "switched off" reads as "Paused in Fondation", Turn on as Resume.
                message(title: "\(Self.machineName(env, url: url)) is paused in Fondation", detail: "Resume it to open this thread.") {
                    button("Resume", primary: true) { if let u = URL(string: url) { store.reconnect(to: u) } }
                    button("Computers", primary: false) { MobileScreens.push(.environments) }
                }
            case .notFound(let env):
                message(title: "Thread not found", detail: "It may be deleted or not on \(env).") {
                    button("Reconnect", primary: true, busy: busy) {
                        busy = true
                        MobileThreadBRouteState.shared.notFound.remove(threadId)
                        Task { @MainActor in await store.loadThread(threadId, includeDiff: false); busy = false }
                    }
                    button("Computers", primary: false) { MobileScreens.push(.environments) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MStyle.screen)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text("Thread").font(.scaled(17, weight: .semibold)).foregroundStyle(MStyle.fg)
                    if let sub = subtitle {
                        Text(sub).font(.scaled(12)).foregroundStyle(MStyle.muted)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// A saved environment's name, never a loopback address (Fondation Connect port: the account machine).
    static func machineName(_ label: String, url: String) -> String {
        let port = URL(string: url)?.port
        return ConnectionMachineName.display(label, relayName: port.flatMap { AccountStore.shared.relayHost(port: $0)?.name })
    }

    private var subtitle: String? {
        switch reason {
        case .unknownEnvironment: nil
        case .unsupported(let e), .notFound(let e): e
        case .switchedOff(let e, let url): Self.machineName(e, url: url)
        }
    }

    private func message<B: View>(title: String, detail: String, @ViewBuilder buttons: () -> B) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                Text(title).font(.scaled(20, weight: .bold)).foregroundStyle(MStyle.fg)
                    .multilineTextAlignment(.center)
                Text(detail).font(.scaled(17)).foregroundStyle(MStyle.muted)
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
                if busy { ProgressView().controlSize(.mini).tint(primary ? MStyle.inverseFg : MStyle.fg) }
                Text(label).font(.scaled(13, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(primary ? MStyle.inverseFg : MStyle.fg)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Capsule().fill(primary ? MStyle.fg : Color.clear))
            .overlay(Capsule().stroke(primary ? Color.clear : MStyle.fg.opacity(0.15), lineWidth: 1))
            .opacity(busy ? 0.55 : 1)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// [threads-B] ThreadCreationFailedCard.tsx: "Could not start task" (danger, small caps), the reason,
/// "Your prompt was kept in the project draft." and the primary button "Edit task".
struct MobileThreadBCreationFailedCard: View {
    let reason: String
    let onEditTask: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Could not start task".uppercased()).font(.scaled(11, weight: .bold)).kerning(1.1)
                .foregroundStyle(MStyle.danger)
                .accessibilityLabel("Could not start task")
            Text(reason).font(.scaled(14)).foregroundStyle(MStyle.fg.opacity(0.8))
            Text("Your prompt was kept in the project draft.").font(.scaled(12)).foregroundStyle(MStyle.fg.opacity(0.8))
            Button(action: onEditTask) {
                Text("Edit task").font(.scaled(14, weight: .semibold)).foregroundStyle(MStyle.inverseFg)
                    .padding(.horizontal, 14).frame(minHeight: 36).background(Capsule().fill(MStyle.fg))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MStyle.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(MStyle.border, lineWidth: 1))
    }
}
