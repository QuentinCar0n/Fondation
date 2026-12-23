import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FondationKit
import ScreenCaptureKit
import SwiftUI

// Settings > SnapShots.
// Un raccourci global capture la fenêtre que l'on utilise dans une autre app et la joint au brouillon
// courant, sans changer d'app. Sur macOS, the app passe par un helper ; Fondation capture en natif :
// raccourci Carbon (aucune permission), ScreenCaptureKit (Screen Recording), texte de l'app via
// l'API Accessibility (optionnel), son, repère sur la fenêtre capturée et animation vers le brouillon.

enum SnapShotPref {
    static let enabled = Pref.snapshots
    /// JSON `SnapShotShortcut` ; vide : défaut (les deux touches Maj).
    static let shortcut = "pref.snapshots.shortcut"
    /// "off" | "soft-pop" (Whoosh, défaut) | "camera-shutter" (Click)
    static let sound = "pref.snapshots.sound"
    static let flash = "pref.snapshots.flash"
    static let animations = "pref.snapshots.animations"
    static let includeText = "pref.snapshots.includeAccessibility"
    /// Étape d'accès franchie une fois (« Test capture and continue »).
    static let accessVerified = "pref.snapshots.accessVerified"
}

/// Raccourci : combinaison avec modificateur ("ctrl+shift+2", code de touche Carbon) ou les deux touches Maj.
struct SnapShotShortcut: Codable, Equatable {
    var spec: String
    var keyCode: UInt32
    static let bothShift = SnapShotShortcut(spec: "both-shift-keys", keyCode: 0)
    /// Raccourci retiré (« Remove shortcut ») : capture par la palette seulement.
    static let none = SnapShotShortcut(spec: "none", keyCode: 0)
    var isModifierPair: Bool { spec == "both-shift-keys" }
    var isNone: Bool { spec == "none" }
    var label: String { isModifierPair ? "Both Shift keys" : KeybindingCatalog.glyphs(spec) }

    static func load() -> SnapShotShortcut {
        let raw = UserDefaults.standard.string(forKey: SnapShotPref.shortcut) ?? ""
        return PrefJSON.decode(raw, as: SnapShotShortcut.self) ?? .bothShift
    }

    static func from(_ event: NSEvent) -> SnapShotShortcut? {
        let f = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Un raccourci global sans modificateur prendrait la touche à toutes les apps.
        guard !f.intersection([.command, .control, .option, .shift]).isEmpty,
              let spec = KeybindingCatalog.shortcut(from: event) else { return nil }
        return SnapShotShortcut(spec: spec, keyCode: UInt32(event.keyCode))
    }

    var carbonModifiers: UInt32 {
        let parts = Set(spec.split(separator: "+").map(String.init))
        var m: UInt32 = 0
        if parts.contains("cmd") { m |= UInt32(cmdKey) }
        if parts.contains("ctrl") { m |= UInt32(controlKey) }
        if parts.contains("alt") { m |= UInt32(optionKey) }
        if parts.contains("shift") { m |= UInt32(shiftKey) }
        return m
    }
}

@MainActor @Observable
final class SnapShotService {
    static let shared = SnapShotService()

    var screenRecording = false
    var accessibility = false
    /// Dernier message de capture (« Couldn't… ») ; nil si tout va bien.
    var lastError: String?
    var lastCaptureAt: Date?
    var registeredShortcut: SnapShotShortcut?
    var registrationError: String?
    /// Vrai pendant l'enregistrement d'un raccourci : le raccourci global ne capture pas.
    var suppressed = false

    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var flagsMonitor: Any?
    private var bothShiftDown = false

    private init() {}

    func refreshPermissions() {
        screenRecording = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }

    func start() {
        refreshPermissions()
        apply()
    }

    /// Enregistre le raccourci courant si SnapShots est activé ; le retire sinon.
    func apply() {
        unregister()
        guard UserDefaults.standard.object(forKey: SnapShotPref.enabled) as? Bool ?? true else { return }
        let s = SnapShotShortcut.load()
        registrationError = register(s)
        if registrationError == nil { registeredShortcut = s }
    }

    /// nil : enregistré ; sinon le message à afficher.
    @discardableResult
    func register(_ s: SnapShotShortcut) -> String? {
        if s.isNone { return nil }
        if s.isModifierPair {
            flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
                let raw = e.modifierFlags.rawValue
                let both = raw & UInt(NX_DEVICELSHIFTKEYMASK) != 0 && raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0
                Task { @MainActor in self?.shiftChanged(both) }
            }
            return nil
        }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        if handler == nil {
            // Only this shortcut's events ("FNSS"): the bots' stop shortcut shares the target.
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr, id.signature == OSType(0x464E_5353) else { return OSStatus(eventNotHandledErr) }
                Task { @MainActor in SnapShotService.shared.fire() }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x464E_5353), id: 1) // "FNSS"
        let status = RegisterEventHotKey(s.keyCode, s.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKey)
        if status == noErr { return nil }
        return status == eventHotKeyExistsErr ? "Another app already uses this shortcut." : "Could not check this shortcut."
    }

    /// Test de disponibilité : enregistre puis retire, sans toucher au raccourci actif.
    func availability(_ s: SnapShotShortcut) -> String? {
        if s.isModifierPair || s.isNone || s == registeredShortcut { return nil }
        var probe: EventHotKeyRef?
        let status = RegisterEventHotKey(s.keyCode, s.carbonModifiers, EventHotKeyID(signature: OSType(0x464E_5350), id: 2), GetApplicationEventTarget(), 0, &probe)
        if let probe { UnregisterEventHotKey(probe) }
        if status == noErr { return nil }
        return status == eventHotKeyExistsErr ? "Another app already uses this shortcut." : "Could not check this shortcut."
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = nil
        registeredShortcut = nil
    }

    private func shiftChanged(_ both: Bool) {
        if both && !bothShiftDown { fire() }
        bothShiftDown = both
    }

    private func fire() {
        guard !suppressed else { return }
        Task { await capture() }
    }

    // MARK: capture

    static func playSound(_ id: String) {
        let base = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/"
        let file = id == "camera-shutter" ? "Shutter.aif" : id == "soft-pop" ? "SentMessage.caf" : nil
        guard let file, let s = NSSound(contentsOfFile: base + file, byReference: true) else { return }
        s.play()
    }

    /// Capture la fenêtre au premier plan d'une autre app (ou `ownWindow` pour le test de l'assistant),
    /// la joint au brouillon et ramène Fondation devant. Renvoie le fichier écrit.
    @discardableResult
    func capture(ownWindow: Bool = false) async -> URL? {
        refreshPermissions()
        let d = UserDefaults.standard
        let sound = d.string(forKey: SnapShotPref.sound) ?? "soft-pop"
        let me = ProcessInfo.processInfo.processIdentifier
        let target: pid_t? = ownWindow ? me : NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == me ? nil : $0.processIdentifier }
        guard let pid = target else { lastError = "Switch to the app you want to capture, then use your shortcut."; return nil }
        if sound != "off" { Self.playSound(sound) }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 40 && $0.isOnScreen }) else {
                lastError = "No window to capture."
                return nil
            }
            let config = SCStreamConfiguration()
            let scale = NSScreen.screens.first { $0.frame.intersects(window.frame) }?.backingScaleFactor ?? 2
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
            let app = window.owningApplication?.applicationName ?? "Window"
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Fondation/SnapShots", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: ".")
            let url = dir.appendingPathComponent("\(app) \(stamp).png")
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { lastError = "Couldn't save the snapshot."; return nil }
            try png.write(to: url)
            var text: URL?
            if d.object(forKey: SnapShotPref.includeText) as? Bool ?? true, accessibility, !ownWindow {
                let body = Self.windowText(pid: pid)
                if !body.isEmpty {
                    let t = dir.appendingPathComponent("\(app) \(stamp).txt")
                    try? body.write(to: t, atomically: true, encoding: .utf8)
                    text = t
                }
            }
            let frame = Self.appKitFrame(window.frame)
            if d.object(forKey: SnapShotPref.flash) as? Bool ?? true { SnapShotEffects.flash(frame) }
            if !ownWindow {
                NSApp.activate(ignoringOtherApps: true)
                if d.object(forKey: SnapShotPref.animations) as? Bool ?? true { SnapShotEffects.fly(image: NSImage(cgImage: image, size: frame.size), from: frame) }
            }
            if !ownWindow {
                NotificationCenter.default.post(name: .fondationAttachFileToChat, object: url)
                if let text { NotificationCenter.default.post(name: .fondationAttachFileToChat, object: text) }
            }
            lastError = nil
            lastCaptureAt = Date()
            d.set(true, forKey: SnapShotPref.accessVerified)
            return url
        } catch {
            screenRecording = CGPreflightScreenCaptureAccess()
            lastError = screenRecording ? "Couldn't capture this window. \(error.localizedDescription)" : "Allow Screen Recording to capture windows."
            return nil
        }
    }

    /// Repère écran ScreenCaptureKit (origine en haut à gauche) vers AppKit (origine en bas à gauche).
    static func appKitFrame(_ r: CGRect) -> CGRect {
        let h = NSScreen.screens.first?.frame.height ?? r.maxY
        return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    /// Texte et commandes de la fenêtre au premier plan (AX), borné en profondeur et en volume.
    static func windowText(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &win) == .success, let root = win else { return "" }
        var lines: [String] = []
        var seen = 0
        func str(_ e: AXUIElement, _ a: String) -> String? {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success, let s = v as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth < 40, seen < 3000, lines.count < 1500 else { return }
            seen += 1
            let role = str(e, kAXRoleAttribute) ?? ""
            let text = str(e, kAXValueAttribute) ?? str(e, kAXTitleAttribute) ?? str(e, kAXDescriptionAttribute)
            if let text, !["AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup"].contains(role) {
                let kind = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
                lines.append(["StaticText", "TextArea", "TextField"].contains(kind) ? text : "[\(kind)] \(text)")
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let list = kids as? [AXUIElement] {
                for k in list { walk(k, depth + 1) }
            }
        }
        // swiftlint:disable:next force_cast
        walk(root as! AXUIElement, 0)
        return lines.joined(separator: "\n")
    }
}

/// Repère sur la fenêtre capturée et vol de la miniature vers Fondation.
@MainActor
enum SnapShotEffects {
    private static func overlay(_ frame: CGRect) -> NSWindow {
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .screenSaver
        w.ignoresMouseEvents = true
        w.hasShadow = false
        w.collectionBehavior = [.canJoinAllSpaces, .transient]
        return w
    }

    static func flash(_ frame: CGRect) {
        let w = overlay(frame)
        let v = NSView(frame: CGRect(origin: .zero, size: frame.size))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        v.layer?.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor
        v.layer?.borderWidth = 2
        v.layer?.cornerRadius = 10
        w.contentView = v
        w.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.35
            w.animator().alphaValue = 0
        }, completionHandler: { w.orderOut(nil) })
    }

    static func fly(image: NSImage, from frame: CGRect) {
        guard let dest = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })?.frame else { return }
        let w = overlay(frame)
        let iv = NSImageView(frame: CGRect(origin: .zero, size: frame.size))
        iv.image = image
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.wantsLayer = true
        iv.layer?.cornerRadius = 10
        iv.layer?.masksToBounds = true
        w.contentView = iv
        w.orderFrontRegardless()
        let size = CGSize(width: 96, height: 96 * frame.height / max(frame.width, 1))
        let target = CGRect(x: dest.midX - size.width / 2, y: dest.minY + 90, width: size.width, height: size.height)
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.45
            c.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            w.animator().setFrame(target, display: true)
            w.animator().alphaValue = 0.15
        }, completionHandler: { w.orderOut(nil) })
    }
}

// MARK: - Page

struct SnapshotsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage(SnapShotPref.enabled) private var enabled = true
    @AppStorage(SnapShotPref.sound) private var sound = "soft-pop"
    @AppStorage(SnapShotPref.flash) private var flash = true
    @AppStorage(SnapShotPref.animations) private var animations = true
    @AppStorage(SnapShotPref.includeText) private var includeText = true
    @AppStorage(SnapShotPref.shortcut) private var shortcutJSON = ""
    @AppStorage(SnapShotPref.accessVerified) private var accessVerified = false
    @AppStorage(Pref.keybindings) private var keybindingsJSON = ""
    @State private var service = SnapShotService.shared
    @State private var wizard: SnapShotSetupStep?
    @State private var candidate: SnapShotShortcut?
    @State private var recording = false
    @State private var monitor: Any?
    @State private var check: String?
    @State private var checking = false
    @State private var busy = false
    @State private var removedNote = false
    @State private var saveError: String?
    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private var saved: SnapShotShortcut { PrefJSON.decode(shortcutJSON, as: SnapShotShortcut.self) ?? .bothShift }
    private var shown: SnapShotShortcut { candidate ?? saved }
    private var changed: Bool { candidate != nil && candidate != saved }
    private var setupComplete: Bool { service.screenRecording && accessVerified && (!includeText || service.accessibility) }

    /// Commande Fondation qui utilise déjà ce raccourci.
    private var conflict: String? {
        guard let c = candidate, !c.isModifierPair else { return nil }
        let list = PrefJSON.decode(keybindingsJSON, as: [Keybinding].self).flatMap { KeybindingCatalog.migrate($0) ?? $0 } ?? KeybindingCatalog.defaults
        guard let hit = list.first(where: { $0.shortcut == c.spec }) else { return nil }
        return KeybindingCatalog.commands.first { $0.command == hit.command }?.title ?? hit.command
    }

    /// What the shortcut is doing right now; empty when there is nothing to report.
    private var shortcutState: String {
        if recording { return "Press your shortcut. Esc cancels." }
        if removedNote { return "Shortcut removed." }
        if let saveError { return "Couldn't save capture settings. \(saveError)" }
        if let c = candidate, c == saved, !c.isNone { return "This shortcut is already set up." }
        if let conflict { return "Fondation already uses this for \"\(conflict)\"." }
        if checking { return "Checking shortcut…" }
        if changed { return check ?? "Ready to save." }
        if saved.isModifierPair && !service.accessibility { return "Allow Accessibility so macOS lets Fondation see both Shift keys." }
        if let e = service.registrationError { return e }
        if !enabled { return "Enable capture to continue" }
        return service.lastCaptureAt != nil ? "Ready to capture" : ""
    }

    /// Setup sheet only: the state, or how to use the shortcut.
    var shortcutStatus: String {
        shortcutState.isEmpty ? "Use \(saved.label) from another app to capture a window." : shortcutState
    }

    private var status: String {
        if busy { return "Updating capture settings…" }
        if !enabled { return "" }
        if let e = service.lastError { return e }
        if !service.screenRecording { return "Check capture access in setup" }
        if !accessVerified { return "Set up active-window snapshots" }
        return service.registeredShortcut != nil ? "Ready to capture" : "Finish shortcut setup"
    }

    var body: some View {
        SSection("SnapShots") {
            SRow("SnapShots", info: "Capture a window and attach it to your current draft.") {
                HStack(spacing: 8) {
                    if enabled && !setupComplete {
                        SSmallButton(service.screenRecording ? "Manage capture" : "Continue setup") { openSetup(.access) }
                    }
                    SSwitch(isOn: Binding(get: { enabled || wizard != nil }, set: { on in
                        if !on { enabled = false; service.apply() }
                        else if service.screenRecording && accessVerified { enabled = true; service.apply() }
                        else { openSetup(.access) }
                    }), label: "Enable snapshots")
                }
            }
            if !status.isEmpty { SMuted(status).padding(.horizontal, 16).padding(.bottom, 10) }
            if enabled {
                SRow("App text", service.accessibility || !includeText
                     ? "" : "Allow Accessibility to include text and controls from the captured app.",
                     info: "Include text and controls when the app makes them available.") {
                    HStack(spacing: 8) {
                        if includeText && !service.accessibility { SSmallButton("Allow") { requestAccessibility() } }
                        SSwitch(isOn: $includeText, label: "Include app text in snapshots")
                    }
                }
                SRow("Shortcut", info: "Capture the window you're using without switching apps.") {
                    HStack(spacing: 6) {
                        shortcutButton
                        if changed {
                            SSmallButton(busy ? "Saving…" : "Save", prominent: true) { saveShortcut() }
                                .disabled(conflict != nil || check != nil || checking || busy)
                            SSmallButton("Cancel") { stopRecording(); candidate = nil; check = nil }
                        } else if saved.isModifierPair && !service.accessibility {
                            SSmallButton("Shortcut permissions") { openShortcutPermissions() }
                        } else if !saved.isNone {
                            SSmallButton("Remove shortcut") { shortcutJSON = PrefJSON.encode(SnapShotShortcut.none); service.apply(); removedNote = true }
                        }
                    }
                }
                if !shortcutState.isEmpty, shortcutState != status { SMuted(shortcutState).padding(.horizontal, 16).padding(.bottom, 10) }
                SRow("Sound") {
                    Menu {
                        Picker("Snapshot sound", selection: $sound) {
                            Text("Off").tag("off")
                            Text("Whoosh (Default)").tag("soft-pop")
                            Text("Click").tag("camera-shutter")
                        }
                        .pickerStyle(.inline)
                        Divider()
                        Button("Play Whoosh") { SnapShotService.playSound("soft-pop") }
                        Button("Play Click") { SnapShotService.playSound("camera-shutter") }
                    } label: {
                        SDropdownLabel(text: sound == "off" ? "Off" : sound == "camera-shutter" ? "Click" : "Whoosh (Default)", width: 170)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Snapshot sound: \(sound == "off" ? "Off" : sound == "camera-shutter" ? "Click" : "Whoosh")")
                }
                SRow("Flash", info: "Show a gentle cue on the captured window.") { SSwitch(isOn: $flash, label: "Flash captured window") }
                SRow("Animation", info: "Animate captured windows into your draft.") { SSwitch(isOn: $animations, label: "Animate snapshots") }
            }
        }
        .sheet(item: $wizard) { step in
            SnapShotSetupSheet(step: step, includeText: $includeText, shortcutButton: AnyView(shortcutButton), shortcutStatus: shortcutStatus,
                               shortcutChanged: changed, wasEnabled: enabled) { action in
                switch action {
                case .close: wizard = nil; stopRecording()
                case .saveAndFinish: saveShortcut(); enabled = true; service.apply(); wizard = nil
                case .verified: enabled = true; service.apply(); wizard = .shortcut
                case .back: wizard = .access
                }
            }
        }
        .onAppear {
            service.refreshPermissions()
            // Captures de parité : FONDATION_SETTINGS_SHEET=snapshot-access | snapshot-shortcut.
            switch ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] {
            case "snapshot-access": wizard = .access
            case "snapshot-shortcut": wizard = .shortcut
            default: break
            }
        }
        .onReceive(poll) { _ in service.refreshPermissions() }
        .onChange(of: enabled) { _, _ in service.apply() }
        .onDisappear { stopRecording() }
    }

    private var shortcutButton: some View {
        Button { recording ? stopRecording() : startRecording() } label: {
            HStack(spacing: 4) {
                if recording {
                    Text("Press shortcut…").font(SFont.ui(13))
                } else if shown.isNone {
                    Text("Change shortcut").font(SFont.ui(13))
                } else {
                    ForEach(shown.isModifierPair ? ["⇧", "⇧"] : KeybindingsSettingsPage.keys(shown.spec), id: \.self) { k in
                        Text(k).font(.system(size: 11, weight: .medium)).padding(.horizontal, 5).frame(minWidth: 20, minHeight: 20)
                            .background(SettingsColors.strong(scheme).opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
            .padding(.horizontal, 8).frame(height: 28).sField().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recording ? "Press shortcut…" : shown.isNone ? "Change snapshot shortcut" : "Record snapshot shortcut, currently \(shown.label)")
    }

    private func startRecording() {
        candidate = candidate ?? saved
        check = nil
        removedNote = false
        saveError = nil
        recording = true
        EscapeMonitor.recordingShortcut = true
        service.suppressed = true
        var heldShift: Set<UInt16> = []
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { e in
            guard recording else { return e }
            if e.type == .flagsChanged {
                if e.keyCode == 56 || e.keyCode == 60 {
                    if e.modifierFlags.contains(.shift) { heldShift.insert(e.keyCode) } else { heldShift.remove(e.keyCode) }
                    if heldShift == [56, 60] { finish(.bothShift) }
                }
                return e
            }
            if e.keyCode == 53 { stopRecording(); candidate = nil; return nil }
            if let s = SnapShotShortcut.from(e) { finish(s) } else { check = "Add a letter, number, or function key to your shortcut." }
            return nil
        }
        if monitor == nil { recording = false; service.suppressed = false; check = "Could not start shortcut recording." }
    }

    private func finish(_ s: SnapShotShortcut) {
        stopRecording()
        candidate = s
        checking = true
        check = service.availability(s)
        checking = false
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
        EscapeMonitor.recordingShortcut = false
        service.suppressed = false
    }

    private func saveShortcut() {
        guard let c = candidate, conflict == nil else { return }
        busy = true
        let previous = shortcutJSON
        shortcutJSON = PrefJSON.encode(c)
        service.apply()
        if let e = service.registrationError {
            // Le raccourci précédent reste actif.
            shortcutJSON = previous
            service.apply()
            saveError = e
        } else {
            saveError = nil
            candidate = nil
            check = nil
        }
        busy = false
    }

    private func openShortcutPermissions() {
        requestAccessibility()
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"), NSWorkspace.shared.open(u) { return }
        saveError = nil
        check = "Couldn't open shortcut permissions"
    }

    private func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    private func openSetup(_ step: SnapShotSetupStep) {
        service.refreshPermissions()
        wizard = service.screenRecording && accessVerified && step == .access ? .shortcut : step
    }
}

enum SnapShotSetupStep: String, Identifiable { case access, shortcut; var id: String { rawValue } }
enum SnapShotSetupAction { case close, saveAndFinish, verified, back }

/// SnapShotSetupDialog (macOS) : Access (Screen Recording, Accessibility), puis Shortcut.
struct SnapShotSetupSheet: View {
    @Environment(\.colorScheme) private var scheme
    let step: SnapShotSetupStep
    @Binding var includeText: Bool
    let shortcutButton: AnyView
    let shortcutStatus: String
    let shortcutChanged: Bool
    let wasEnabled: Bool
    let act: (SnapShotSetupAction) -> Void
    @State private var service = SnapShotService.shared
    @State private var working = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set up snapshots").font(.system(size: 16, weight: .semibold))
            HStack(spacing: 6) {
                stepChip("Access", active: step == .access)
                LucideIcon(name: "chevron-right", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                stepChip("Shortcut", active: step == .shortcut)
            }
            if step == .access { access } else { shortcut }
            HStack {
                if step == .shortcut { SButton("Back") { act(.back) } }
                Spacer()
                SButton(wasEnabled ? "Close" : "Finish later") { act(.close) }
                if step == .access {
                    SButton(working ? "Working…" : failed ? "Try again" : service.screenRecording ? "Test capture and continue" : "Allow capture", prominent: true) { primary() }
                        .disabled(working)
                } else {
                    SButton(shortcutChanged ? "Save and finish" : "Done", prominent: true) { act(.saveAndFinish) }
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in service.refreshPermissions() }
    }

    private func stepChip(_ t: String, active: Bool) -> some View {
        Text(t).font(SFont.ui(12, .medium)).padding(.horizontal, 8).padding(.vertical, 3)
            .background(active ? SettingsColors.strong(scheme).opacity(0.1) : .clear, in: Capsule())
            .foregroundStyle(active ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
    }

    @ViewBuilder private var access: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(service.screenRecording ? "Capture is ready" : "Allow snapshots").font(SFont.ui(14, .medium))
            SMuted(service.screenRecording ? "Next, choose your shortcut." : "Allow each permission, then continue.")
        }
        permissionRow("Screen Recording", "Capture the window you're using.", granted: service.screenRecording) {
            _ = CGRequestScreenCaptureAccess()
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
        permissionRow("Accessibility", includeText ? "Include text and controls from the captured app." : "Optional. Include text and controls from the captured app.",
                      granted: service.accessibility) {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        if failed {
            VStack(alignment: .leading, spacing: 2) {
                Text("Let's try that again").font(SFont.ui(13, .medium))
                Text(service.lastError.map { "Couldn't check capture setup. \($0)" } ?? "Couldn't check snapshots. Try again to continue.")
                    .font(SFont.ui(13)).foregroundStyle(.red)
            }
        }
    }

    private func permissionRow(_ title: String, _ detail: String, granted: Bool, allow: @escaping () -> Void) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(SFont.ui(13, .medium))
                SMuted(detail)
            }
            Spacer()
            if granted {
                LucideIcon(name: "check", size: 14).foregroundStyle(.green).accessibilityLabel("\(title) allowed")
            } else {
                SSmallButton("Allow") { allow() }
            }
        }
        .padding(12).sField()
    }

    @ViewBuilder private var shortcut: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Choose your shortcut").font(SFont.ui(14, .medium))
            SMuted("Use both Shift keys, or record a different shortcut.")
        }
        HStack { shortcutButton; Spacer() }
        SMuted(shortcutStatus)
        SMuted("Click the shortcut, then press the keys you want.")
    }

    private func primary() {
        service.refreshPermissions()
        guard service.screenRecording else {
            _ = CGRequestScreenCaptureAccess()
            return
        }
        working = true
        Task {
            // Test : capture de la fenêtre de Fondation, sans la joindre ailleurs que dans le brouillon courant.
            let ok = await service.capture(ownWindow: true) != nil
            working = false
            failed = !ok
            if ok { act(.verified) }
        }
    }
}
