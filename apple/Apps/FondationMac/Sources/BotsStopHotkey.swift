import AppKit
import Carbon.HIToolbox
import FondationKit

/// Global shortcut that stops every bot (SPEC 4.2), read from KV `bots.stop_hotkey`
/// (default `ctrl+option+cmd+.`). Registered with Carbon `RegisterEventHotKey` like the SnapShots
/// shortcut: no permission needed, and it works while another app is in front.
///
/// The Mac app owns the shortcut: while the app is closed, the Stop button of the helper's
/// banner is the way to stop bots from the Mac.
///
/// It is the emergency stop of the screen this Mac shows, so it talks to this Mac's own daemon
/// (the one that drives the helper), even while the window is connected to another environment:
/// the shortcut is read from that daemon's KV, and `stop-all` goes to it (and also to the
/// connected environment when it is another one).
@MainActor @Observable
final class BotsStopHotkey {
    static let shared = BotsStopHotkey()

    /// Shortcut registered now; nil when none is (failed, invalid, or not started).
    private(set) var registered: StopHotkey?
    /// Why the shortcut from the daemon is not registered ("Another app already uses this shortcut.").
    private(set) var registrationError: String?
    /// True while Settings records a new shortcut: pressing it then does not stop the bots.
    var suppressed = false

    @ObservationIgnored private weak var store: FondationStoreViewModel?
    @ObservationIgnored private var hotKey: EventHotKeyRef?
    @ObservationIgnored private var handler: EventHandlerRef?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private var started = false
    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config)
    }()

    /// "FNBS": tells this shortcut's events apart from the SnapShots one ("FNSS") on the same target.
    static let signature = OSType(0x464E_4253)
    private static let probeSignature = OSType(0x464E_4250)

    private init() {}

    /// At app start. Reads the shortcut again whenever the app becomes active and every minute,
    /// so a change made on another device is picked up. `FONDATION_NO_STOP_HOTKEY=1` (isolated captures) skips it,
    /// so a test copy never takes the user's shortcut.
    func start(_ store: FondationStoreViewModel) {
        guard ProcessInfo.processInfo.environment["FONDATION_NO_STOP_HOTKEY"] != "1", !started else { return }
        started = true
        self.store = store
        installHandler()
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in await BotsStopHotkey.shared.reload() }
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in await BotsStopHotkey.shared.reload() }
        }
        Task { await reload() }
    }

    // MARK: Local daemon

    /// Base URL of this Mac's own daemon, whatever environment the window is connected to:
    /// the explicit daemon when one is set, the development daemon (:7433) in Debug, else the
    /// app's daemon from its `daemon.json` (or the port it last used).
    nonisolated static func localDaemonURL() -> URL {
        if let explicit = DaemonSupervisor.explicitDaemonURL { return explicit }
        #if DEBUG
        return DaemonSupervisor.url(port: 7433)
        #else
        if let sidecar = DaemonSupervisor.liveSidecar(in: DaemonSupervisor.appDataDirectory) {
            return DaemonSupervisor.url(port: sidecar.port)
        }
        let saved = UserDefaults.standard.integer(forKey: "fondation.app.daemonPort")
        return DaemonSupervisor.url(port: saved > 0 ? saved : DaemonSupervisor.preferredPort)
        #endif
    }

    /// Same daemon when scheme, host and port match (`localhost` and `127.0.0.1` count as one).
    nonisolated static func sameDaemon(_ a: URL, _ b: URL) -> Bool {
        func key(_ u: URL) -> String {
            let host = (u.host ?? "").lowercased()
            let h = host == "localhost" || host == "::1" ? "127.0.0.1" : host
            return "\(u.scheme ?? "http")://\(h):\(u.port ?? (u.scheme == "https" ? 443 : 80))"
        }
        return key(a) == key(b)
    }

    /// HTTP status (0 when unreachable) and body of a request to this Mac's daemon.
    private func local(_ path: String, method: String = "GET", body: Data? = nil) async -> (Int, Data) {
        var req = URLRequest(url: Self.localDaemonURL().appendingPathComponent(path))
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        // With the daemon's API token: the daemon refuses a bots setting write without it.
        let session = self.session
        guard let (data, resp) = try? await LocalDaemonAuth.shared.send(req, perform: { try await session.data(for: $0) }),
              let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }

    /// `bots.stop_hotkey` as this Mac's daemon has it (Settings > Bots shows this one).
    func fetchSavedShortcut() async -> (Int, Data) {
        await local("api/kv/\(BotsKV.stopHotkey)")
    }

    /// Writes the shortcut to this Mac's daemon, then registers it. The HTTP status of the write.
    func saveShortcut(_ hotkey: StopHotkey) async -> Int {
        let body = (try? JSONEncoder().encode(hotkey.spec)) ?? Data()
        return await local("api/kv/\(BotsKV.stopHotkey)", method: "PUT", body: body).0
    }

    /// Reads `bots.stop_hotkey` and registers it. An unreachable daemon keeps the current
    /// registration, or the default when nothing is registered yet.
    func reload() async {
        guard started else { return }
        let (code, data) = await fetchSavedShortcut()
        let wanted: StopHotkey?
        let invalid: Bool
        switch code {
        case 200..<300:
            wanted = StopHotkey.fromKV(data)
            invalid = wanted == nil
        case 404:
            wanted = StopHotkey.fromKV(nil)
            invalid = false
        default:
            guard registered == nil else { return }
            wanted = StopHotkey.parse(StopHotkey.defaultValue)
            invalid = false
        }
        if invalid {
            unregister()
            registrationError = "The saved stop shortcut is not valid. Record a new one."
            return
        }
        guard let wanted, wanted != registered || registrationError != nil else { return }
        apply(wanted)
    }

    /// Registers `hotkey` in place of the current one. nil on success, else the message shown.
    @discardableResult
    func apply(_ hotkey: StopHotkey) -> String? {
        guard started else { return nil }
        unregister()
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(hotkey.keyCode, hotkey.carbonModifiers, id, GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyExclusive), &ref)
        if status == noErr {
            hotKey = ref
            registered = hotkey
            registrationError = nil
            return nil
        }
        registrationError = Self.message(status, hotkey)
        return registrationError
    }

    /// Whether `hotkey` can be registered, without touching the current one. nil when it can.
    func availability(_ hotkey: StopHotkey) -> String? {
        if hotkey == registered { return nil }
        if Self.usedBySnapShots(hotkey) { return Self.snapShotsConflict }
        var probe: EventHotKeyRef?
        let status = RegisterEventHotKey(hotkey.keyCode, hotkey.carbonModifiers, EventHotKeyID(signature: Self.probeSignature, id: 2),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &probe)
        if let probe { UnregisterEventHotKey(probe) }
        return status == noErr ? nil : Self.message(status, hotkey)
    }

    private static let snapShotsConflict = "SnapShots already uses this shortcut."

    private static func usedBySnapShots(_ hotkey: StopHotkey) -> Bool {
        guard let s = SnapShotService.shared.registeredShortcut, !s.isModifierPair, !s.isNone else { return false }
        return s.keyCode == hotkey.keyCode && s.carbonModifiers == hotkey.carbonModifiers
    }

    private func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        registered = nil
    }

    private static func message(_ status: OSStatus, _ hotkey: StopHotkey) -> String {
        guard status == eventHotKeyExistsErr else { return "Could not check this shortcut." }
        return usedBySnapShots(hotkey) ? snapShotsConflict : "Another app already uses this shortcut."
    }

    /// One handler for the app's hot keys: it takes only events with this shortcut's signature
    /// and lets the others (SnapShots) through.
    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == BotsStopHotkey.signature else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in BotsStopHotkey.shared.fire() }
            return noErr
        }, 1, &spec, nil, &handler)
    }

    private func fire() {
        guard !suppressed else { return }
        Task { await stopAll() }
    }

    /// Stops every bot of this Mac's daemon, and of the connected environment when it is another
    /// one. Success means every daemon asked accepted: a sound plays (the window is often behind
    /// the app a bot drives), then a toast. A daemon that fails or cannot be reached gives an
    /// error sound and toast naming it, never a success.
    func stopAll(connected: FondationStoreViewModel? = nil) async {
        let store = connected ?? store
        let local = Self.localDaemonURL()
        let localOK: Bool
        /// nil: the connected environment is this Mac's daemon.
        var remoteOK: Bool?
        if let store, Self.sameDaemon(store.baseURL, local) {
            localOK = await store.stopAllBots()
        } else {
            let (code, _) = await self.local("api/bots/stop-all", method: "POST")
            localOK = (200..<300).contains(code)
            if let store { remoteOK = await store.stopAllBots() }
        }
        let feedback = Self.stopFeedback(localOK: localOK, remoteOK: remoteOK)
        NSSound(named: feedback.success ? "Funk" : "Basso")?.play()
        _ = ToastCenter.shared.show(feedback.success ? .info : .error, feedback.title, description: feedback.detail)
    }

    /// Toast for a global stop: success only when this Mac's daemon and the connected one (when
    /// it is another) both accepted.
    nonisolated static func stopFeedback(localOK: Bool, remoteOK: Bool?) -> (success: Bool, title: String, detail: String) {
        switch (localOK, remoteOK) {
        case (true, nil), (true, true):
            return (true, "All bots stopped", "Resume them from the menu bar or a bot's page.")
        case (true, false):
            return (false, "Bots on the connected environment were not stopped",
                    "This Mac's bots are stopped, but the connected environment did not answer. Try again.")
        case (false, true):
            return (false, "Bots on this Mac were not stopped",
                    "The connected environment stopped its bots, but Fondation's daemon on this Mac did not answer.")
        case (false, _):
            return (false, "Could not stop the bots", "Fondation's daemon on this Mac did not answer.")
        }
    }
}
