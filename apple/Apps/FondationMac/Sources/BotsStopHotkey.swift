import AppKit
import Carbon.HIToolbox
import FondationKit

/// Global shortcut that stops every bot (SPEC 4.2), read from KV `bots.stop_hotkey`
/// (default `ctrl+option+cmd+.`). Registered with Carbon `RegisterEventHotKey` like the SnapShots
/// shortcut: no permission needed, and it works while another app is in front.
///
/// The Mac app owns the shortcut: while the app is closed, the Stop button of the helper's
/// banner is the way to stop bots from the Mac.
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
    @ObservationIgnored private var started = false

    /// "FNBS": tells this shortcut's events apart from the SnapShots one ("FNSS") on the same target.
    static let signature = OSType(0x464E_4253)
    private static let probeSignature = OSType(0x464E_4250)

    private init() {}

    /// At app start. Reads the shortcut again whenever the app becomes active, so a change made
    /// on another device is picked up. `FONDATION_NO_STOP_HOTKEY=1` (isolated captures) skips it,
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
        Task { await reload() }
    }

    /// Reads `bots.stop_hotkey` and registers it. An unreachable daemon keeps the current
    /// registration, or the default when nothing is registered yet.
    func reload() async {
        guard started, let store else { return }
        let (code, data) = await store.fetchKVStatus(BotsKV.stopHotkey)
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
        let status = RegisterEventHotKey(hotkey.keyCode, hotkey.carbonModifiers, id, GetApplicationEventTarget(), 0, &ref)
        if status == noErr {
            hotKey = ref
            registered = hotkey
            registrationError = nil
            return nil
        }
        registrationError = Self.message(status)
        return registrationError
    }

    /// Whether `hotkey` can be registered, without touching the current one. nil when it can.
    func availability(_ hotkey: StopHotkey) -> String? {
        if hotkey == registered { return nil }
        var probe: EventHotKeyRef?
        let status = RegisterEventHotKey(hotkey.keyCode, hotkey.carbonModifiers, EventHotKeyID(signature: Self.probeSignature, id: 2),
                                         GetApplicationEventTarget(), 0, &probe)
        if let probe { UnregisterEventHotKey(probe) }
        return status == noErr ? nil : Self.message(status)
    }

    private func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        registered = nil
    }

    private static func message(_ status: OSStatus) -> String {
        status == eventHotKeyExistsErr ? "Another app already uses this shortcut." : "Could not check this shortcut."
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
        guard !suppressed, let store else { return }
        Task {
            await store.stopAllBots()
            if store.botsStopped {
                _ = ToastCenter.shared.show(.info, "All bots stopped", description: "Resume them from the menu bar or a bot's page.")
            } else {
                _ = ToastCenter.shared.show(.error, "Could not stop the bots", description: "The daemon did not answer.")
            }
        }
    }
}
