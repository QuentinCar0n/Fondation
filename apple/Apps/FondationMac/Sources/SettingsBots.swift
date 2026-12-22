import AppKit
import Carbon.HIToolbox
import FondationKit
import SwiftUI

/// Settings > Bots: global settings shared by every bot, kept in the daemon's KV store:
/// the stop shortcut (`bots.stop_hotkey`), the apps never captured (`bots.never_capture`) and
/// how long the journal is kept (`bots.journal_retention_days`). Also the way in to New bot and
/// to the helper's permissions.
struct BotsSettingsPage: View {
    @Bindable var store: FondationStoreViewModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @State private var hotkey = BotsStopHotkey.shared
    @State private var helper: BotHelperStatus?
    @State private var savedSpec: String?
    @State private var candidate: StopHotkey?
    /// Why the recorded shortcut cannot be registered; nil when it can.
    @State private var candidateCheck: String?
    @State private var recording = false
    @State private var monitor: Any?
    @State private var shortcutNote: String?
    @State private var neverCapture: [String]?
    @State private var newApp = ""
    @State private var openApps: [(id: String, name: String)] = []
    @State private var retention: Int?
    @State private var loadFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // No bot yet: the same empty state as iPhone and iPad (BotsOverviewViews.swift).
            if store.bots.isEmpty {
                BotsEmptyHero { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
                    .padding(.horizontal, 16).padding(.bottom, 24)
            }
            botsSection
            stopSection
            privacySection
        }
        .task { await load() }
        .onDisappear { stopRecording() }
    }

    // MARK: Bots and helper

    private var botsSection: some View {
        SSection("Bots", info: "Bots work on this Mac with their own thread, memory and journal.") {
            SRow("Bots", store.bots.isEmpty ? "No bots yet." : store.bots.count == 1 ? "1 bot." : "\(store.bots.count) bots.") {
                SSmallButton("New bot…", icon: "plus") { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
            }
            SRow("Computer helper", helperDetail) {
                SSmallButton("Permissions…", icon: "lock.shield") { BotsRouter.shared.request(.permissions, openWindow: openWindow) }
            }
            if loadFailed {
                SMuted("Could not read the bots settings from the daemon.").padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
    }

    private var helperDetail: String {
        guard let helper else { return "Checking…" }
        guard helper.running else { return "Fondation Computer Helper is not running." }
        let missing = BotPermissionRow.allCases.filter { $0.granted(helper) == false }.map(\.title)
        let version = helper.version.map { "Version \($0). " } ?? ""
        if missing.isEmpty { return version + "Running with the permissions bots need." }
        return version + "Missing: " + missing.joined(separator: ", ") + "."
    }

    // MARK: Stop shortcut

    private var stopSection: some View {
        SSection("Stop all bots") {
            SRow("Stop shortcut", info: "Stops every bot on this Mac from any app, while Fondation is open. When it is closed, use Stop on the helper's banner.") {
                HStack(spacing: 6) {
                    shortcutButton
                    if let candidate, candidate.spec != savedSpec {
                        SSmallButton("Save", prominent: true) { Task { await saveShortcut(candidate) } }
                            .disabled(candidateCheck != nil)
                        SSmallButton("Cancel") { stopRecording(); self.candidate = nil; candidateCheck = nil; shortcutNote = nil }
                    } else if savedSpec != nil, savedSpec != StopHotkey.defaultValue {
                        SSmallButton("Use default") { Task { await saveShortcut(StopHotkey.parse(StopHotkey.defaultValue)) } }
                    }
                }
            }
            if let shortcutStatus { SMuted(shortcutStatus).padding(.horizontal, 16).padding(.bottom, 10) }
        }
    }

    private var shown: StopHotkey? { candidate ?? savedSpec.flatMap(StopHotkey.parse) }

    /// Nil when the saved shortcut is active: the button already shows it.
    private var shortcutStatus: String? {
        if recording { return "Press the new shortcut with two of Control, Option and Command. Esc cancels." }
        if let shortcutNote { return shortcutNote }
        if let candidate, candidate.spec != savedSpec {
            return candidateCheck ?? "Ready to save."
        }
        if let e = hotkey.registrationError { return e }
        return hotkey.registered == nil ? "The shortcut is not registered on this Mac." : nil
    }

    private var shortcutButton: some View {
        Button { recording ? stopRecording() : startRecording() } label: {
            HStack(spacing: 4) {
                if recording {
                    Text("Press shortcut…").font(SFont.ui(13))
                } else if let shown {
                    ForEach(Array(shown.display.map(String.init).enumerated()), id: \.offset) { _, k in
                        Text(k).font(.system(size: 11, weight: .medium)).padding(.horizontal, 5).frame(minWidth: 20, minHeight: 20)
                            .background(SettingsColors.strong(scheme).opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                    }
                } else {
                    Text("Record shortcut").font(SFont.ui(13))
                }
            }
            .padding(.horizontal, 8).frame(height: 28).sField().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recording ? "Press shortcut…" : "Record stop shortcut, currently \(shown?.display ?? "none")")
    }

    private func startRecording() {
        shortcutNote = nil
        recording = true
        hotkey.suppressed = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { e in
            guard recording else { return e }
            if e.keyCode == UInt16(kVK_Escape), e.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                stopRecording()
                return nil
            }
            if let h = StopHotkey(keyCode: UInt32(e.keyCode), carbonModifiers: Self.carbonModifiers(e.modifierFlags)) {
                candidate = h
                candidateCheck = hotkey.availability(h)
                stopRecording()
            } else {
                shortcutNote = "Use two of Control, Option and Command with a key, or one of them with a function key."
            }
            return nil
        }
        if monitor == nil { recording = false; hotkey.suppressed = false; shortcutNote = "Could not start shortcut recording." }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
        hotkey.suppressed = false
    }

    static func carbonModifiers(_ f: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if f.contains(.control) { m |= UInt32(controlKey) }
        if f.contains(.option) { m |= UInt32(optionKey) }
        if f.contains(.shift) { m |= UInt32(shiftKey) }
        if f.contains(.command) { m |= UInt32(cmdKey) }
        return m
    }

    private func saveShortcut(_ h: StopHotkey?) async {
        guard let h else { return }
        let code = await hotkey.saveShortcut(h)
        guard (200..<300).contains(code) else {
            shortcutNote = code == 403 ? "This setting is locked on this Mac."
                : code == 401 ? NativeRefusal.localTokenRequired.message
                : code == 0 ? "Could not save the shortcut: Fondation's daemon on this Mac did not answer." : "Could not save the shortcut."
            return
        }
        savedSpec = h.spec
        candidate = nil
        candidateCheck = nil
        shortcutNote = nil
        if let e = hotkey.apply(h) { shortcutNote = "Saved, but not active here: \(e)" }
    }

    // MARK: Privacy

    private var privacySection: some View {
        SSection("Privacy") {
            SStackRow("Never captured", info: "Bots never see these apps: they are left out of every capture and their controls are never read. The list applies to every bot, from its next turn.") {
                if let list = neverCapture {
                    if list.isEmpty {
                        Text("No app. Every app can be captured.").font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                    } else {
                        ForgeFlowLayout(spacing: 6) {
                            ForEach(list, id: \.self) { id in
                                SChip(text: BotSettingsTab.appName(id)) { Task { await editNeverCapture { $0.removeAll { $0 == id } } } }
                                    .help(id)
                            }
                        }
                    }
                    HStack(spacing: 7) {
                        STextField(placeholder: "Bundle ID, like com.apple.Passwords", text: $newApp, width: nil, height: 28) { addNeverCapture(newApp) }
                            .accessibilityLabel("Bundle ID never to capture")
                        SSmallButton("Add", icon: "plus") { addNeverCapture(newApp) }
                            .disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
                            .accessibilityLabel("Add app never to capture")
                        Menu {
                            let open = openApps.filter { !list.contains($0.id) }
                            if open.isEmpty { Text("No other app is open") }
                            ForEach(open, id: \.id) { app in
                                Button(app.name) { addNeverCapture(app.id) }
                            }
                        } label: {
                            SDropdownLabel(text: "Add an open app", width: 150)
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Add an open app")
                        if Set(list) != Set(BotsKV.defaultNeverCapture) {
                            SSmallButton("Restore defaults") { Task { await editNeverCapture { $0 = BotsKV.defaultNeverCapture } } }
                        }
                    }
                } else {
                    Text("Loading…").font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                }
            }
            SRow("Keep the journal for", info: "Actions and their thumbnails are deleted after this many days.") {
                HStack(spacing: 6) {
                    if let retention {
                        BotNumberField(shown: String(retention), range: BotsKV.journalRetentionRange,
                                       label: "Journal retention in days") { d in await saveRetention(d) }
                    }
                    Text("days").font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            openApps = BotSettingsTab.runningApps()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            openApps = BotSettingsTab.runningApps()
        }
    }

    private func addNeverCapture(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        Task { await editNeverCapture { if !$0.contains(id) { $0.append(id) } } }
    }

    /// Re-reads the list, applies `change`, writes it back: an edit made elsewhere is not lost.
    private func editNeverCapture(_ change: (inout [String]) -> Void) async {
        let (code, data) = await store.fetchKVStatus(BotsKV.neverCapture)
        guard code == 404 || (200..<300).contains(code) else {
            BotSettingsTab.toastError("Could not save the list", "The daemon did not answer.")
            return
        }
        var list = BotsKV.neverCaptureList(code == 404 ? nil : data)
        change(&list)
        let status = await store.putKVStatus(BotsKV.neverCapture, json: Self.json(list))
        if (200..<300).contains(status) {
            neverCapture = list
        } else {
            neverCapture = BotsKV.neverCaptureList(code == 404 ? nil : data)
            BotSettingsTab.toastError("Could not save the list", Self.refusalText(status))
        }
    }

    /// Text of a refused bots setting write: locked by policy (403), or the API token missing (401).
    static func refusalText(_ status: Int) -> String {
        switch status {
        case 403: "This setting is locked on this Mac."
        case 401: NativeRefusal.localTokenRequired.message
        default: "The daemon refused the change."
        }
    }

    private func saveRetention(_ days: Int) async -> Bool {
        let status = await store.putKVStatus(BotsKV.journalRetentionDays, json: Self.json(days))
        if (200..<300).contains(status) {
            retention = days
            return true
        }
        BotSettingsTab.toastError("Could not save the journal retention", Self.refusalText(status))
        return false
    }

    // MARK: Load

    private func load() async {
        openApps = BotSettingsTab.runningApps()
        async let helperStatus = store.botHelperStatus()
        // The stop shortcut belongs to this Mac's daemon, whatever environment is connected.
        async let hk = hotkey.fetchSavedShortcut()
        async let nc = store.fetchKVStatus(BotsKV.neverCapture)
        async let jr = store.fetchKVStatus(BotsKV.journalRetentionDays)
        let (h, k, n, j) = await (helperStatus, hk, nc, jr)
        helper = h
        loadFailed = [k.0, n.0, j.0].contains { $0 != 404 && !(200..<300).contains($0) }
        savedSpec = StopHotkey.fromKV(k.0 == 404 || loadFailed ? nil : k.1)?.spec
        neverCapture = BotsKV.neverCaptureList(n.0 == 404 || loadFailed ? nil : n.1)
        retention = BotsKV.journalRetentionDays(j.0 == 404 || loadFailed ? nil : j.1)
        // Pick up a change made on another device.
        await hotkey.reload()
    }

    static func json<T: Encodable>(_ value: T) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data("null".utf8)
    }
}
