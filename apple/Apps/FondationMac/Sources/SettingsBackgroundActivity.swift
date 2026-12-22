import SwiftUI
import AppKit
import IOKit.ps
import UniformTypeIdentifiers
import FondationKit

// Parité des pages General / Appearance / About / Archive / Labs :
// activité en arrière-plan (profil + intervalles + moniteur d'alimentation de l'hôte),
// mélange de thèmes clair/sombre, import de thème, sélecteur de police, avis open source.

// ── Background activity ──

/// Politique partagée (`backgroundActivity`) : un profil (balanced, performance,
/// battery-saver) ou « advanced » (intervalles personnalisés + politique partagée).
/// Le moniteur interroge l'état d'alimentation de l'hôte (écran verrouillé, Low Power Mode,
/// batterie) à l'intervalle actif ou inactif, et `allowsProbes()` dit si une sonde peut partir.
@MainActor @Observable
final class BackgroundActivity {
    static let shared = BackgroundActivity()

    nonisolated static let policyKey = "pref.maint.backgroundPolicy"          // politique partagée en mode advanced
    nonisolated static let activeIntervalKey = "pref.maint.hostPowerActiveSecs"
    nonisolated static let idleIntervalKey = "pref.maint.hostPowerIdleSecs"
    nonisolated static let defaultHealth = 300
    nonisolated static let defaultActive = 15
    nonisolated static let defaultIdle = 60
    static let profiles: [(String, String)] = [("balanced", "Balanced"), ("performance", "Performance"), ("battery-saver", "Battery saver")]
    static let descriptions: [String: String] = [
        "balanced": "Pauses probes for idle clients, locked hosts, or low power mode.",
        "performance": "Allows scoped background probes while any subscribed client remains connected.",
        "battery-saver": "Also pauses background probes when the host or client is on battery.",
    ]

    private(set) var hostLocked = false
    private(set) var lowPower = false
    private(set) var onBattery = false
    @ObservationIgnored private var monitor: Task<Void, Never>?

    /// Profil choisi ; l'ancienne valeur « saver » devient « battery-saver ».
    static var option: String {
        let v = UserDefaults.standard.string(forKey: Pref.backgroundProfile) ?? "balanced"
        return v == "saver" ? "battery-saver" : v
    }

    /// Politique effectivement appliquée (celle du profil, ou la politique partagée en mode advanced).
    static var policy: String {
        option == "advanced" ? (UserDefaults.standard.string(forKey: policyKey) ?? "balanced") : option
    }

    static var isDefault: Bool {
        let d = UserDefaults.standard
        return option == "balanced" && d.object(forKey: policyKey) == nil
            && d.object(forKey: activeIntervalKey) == nil && d.object(forKey: idleIntervalKey) == nil
            && d.object(forKey: Pref.providerHealthInterval) == nil
    }

    static func reset() {
        let d = UserDefaults.standard
        for k in [Pref.backgroundProfile, policyKey, activeIntervalKey, idleIntervalKey, Pref.providerHealthInterval] { d.removeObject(forKey: k) }
    }

    /// Vrai si une sonde de fond (santé des providers) peut partir maintenant.
    func allowsProbes() -> Bool {
        startMonitor()
        sample()
        switch Self.policy {
        case "performance": return true
        case "battery-saver": return NSApp.isActive && !hostLocked && !lowPower && !onBattery
        default: return NSApp.isActive && !hostLocked && !lowPower
        }
    }

    /// « Host power monitor » / « Idle host monitor » : sondage à l'intervalle actif quand l'app
    /// est au premier plan, à l'intervalle inactif sinon.
    func startMonitor() {
        guard monitor == nil else { return }
        monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.sample()
                let d = UserDefaults.standard
                let active = d.object(forKey: Self.activeIntervalKey) as? Int ?? Self.defaultActive
                let idle = d.object(forKey: Self.idleIntervalKey) as? Int ?? Self.defaultIdle
                try? await Task.sleep(for: .seconds(max(5, NSApp.isActive ? active : idle)))
            }
        }
    }

    private func sample() {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
        let low = ProcessInfo.processInfo.isLowPowerModeEnabled
        var battery = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
            battery = type == kIOPMBatteryPowerKey
        }
        if locked != hostLocked { hostLocked = locked }
        if low != lowPower { lowPower = low }
        if battery != onBattery { onBattery = battery }
    }
}

/// Ligne « Background activity » (Maintenance) : profil, description, ↺, ⓘ et ⚙ en mode advanced.
struct BackgroundActivityRow: View {
    @Environment(\.colorScheme) private var scheme
    /// Projet de la barre de portée : la politique vaut pour tout l'environnement.
    var scopeProject: String
    @AppStorage(Pref.backgroundProfile) private var profile = "balanced"
    @AppStorage(BackgroundActivity.policyKey) private var policy = "balanced"
    @AppStorage(BackgroundActivity.activeIntervalKey) private var activeSecs = BackgroundActivity.defaultActive
    @AppStorage(BackgroundActivity.idleIntervalKey) private var idleSecs = BackgroundActivity.defaultIdle
    @AppStorage(Pref.providerHealthInterval) private var healthSecs = BackgroundActivity.defaultHealth
    @State private var info = false
    @State private var advanced = false

    private var option: String { profile == "saver" ? "battery-saver" : profile }
    private var advancedLabel: String { scopeProject.isEmpty ? "Advanced" : "Advanced (one environment)" }

    private var detail: String {
        if option == "advanced" {
            let name = BackgroundActivity.profiles.first { $0.0 == policy }?.1 ?? "Balanced"
            return "Uses custom intervals. Shared policy: \(name)."
        }
        return BackgroundActivity.descriptions[option] ?? BackgroundActivity.descriptions["balanced"]!
    }

    private var changed: Bool {
        option != "balanced" || policy != "balanced" || activeSecs != BackgroundActivity.defaultActive
            || idleSecs != BackgroundActivity.defaultIdle || healthSecs != BackgroundActivity.defaultHealth
    }

    var body: some View {
        SRow("Background activity", detail) {
            HStack(spacing: 8) {
                SPicker(value: Binding(get: { option }, set: { v in
                    profile = v
                    if v == "advanced" { advanced = true }
                }), options: BackgroundActivity.profiles + [("advanced", advancedLabel)], width: 160, label: "Background activity profile")
                if option == "advanced" {
                    Button { advanced = true } label: {
                        LucideIcon(name: "settings", size: 14).foregroundStyle(SettingsColors.strong(scheme))
                            .frame(width: 28, height: 28).sField().contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Configure advanced background activity")
                    .help("Configure background activity")
                }
            }
        }
        .titleExtra {
            HStack(spacing: 2) {
                Button { info.toggle() } label: {
                    LucideIcon(name: "info", size: 14).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Background policy details")
                .popover(isPresented: $info) {
                    Text("This shared policy gates background work such as Git refreshes and provider health probes after their individual intervals elapse.")
                        .font(.system(size: 12.5)).padding(12).frame(width: 300)
                }
                SResetIcon(changed, label: "Reset background activity to default") { BackgroundActivity.reset() }
            }
        }
        .sheet(isPresented: $advanced) { BackgroundActivityAdvancedSheet { advanced = false } }
        .task { BackgroundActivity.shared.startMonitor() }
    }
}

/// Dialogue « Background Activity » (mode advanced).
struct BackgroundActivityAdvancedSheet: View {
    @Environment(\.colorScheme) private var scheme
    let onDone: () -> Void
    @AppStorage(BackgroundActivity.policyKey) private var policy = "balanced"
    @AppStorage(BackgroundActivity.activeIntervalKey) private var activeSecs = BackgroundActivity.defaultActive
    @AppStorage(BackgroundActivity.idleIntervalKey) private var idleSecs = BackgroundActivity.defaultIdle
    @AppStorage(Pref.providerHealthInterval) private var healthSecs = BackgroundActivity.defaultHealth

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Background Activity").font(.system(size: 16, weight: .semibold))
                Text("Tune the shared power policy and the background intervals that feed it.")
                    .font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
            }
            item("Shared policy", "Controls whether background work may run after a subscribed interval fires.") {
                SPicker(value: $policy, options: BackgroundActivity.profiles, width: 160, label: "Shared background policy")
            }
            item("Provider health interval", "Refresh provider availability, versions, and auth state. Model catalog updates follow Provider update checks.") {
                SStepper(value: $healthSecs, range: 30...3600, step: 30, label: "provider health interval", unit: "seconds")
            }
            item("Host power monitor", "Poll host power state while clients are active.") {
                SStepper(value: $activeSecs, range: 5...600, step: 5, label: "active host power interval", unit: "seconds")
            }
            item("Idle host monitor", "Poll host power state when no foreground client is active.") {
                SStepper(value: $idleSecs, range: 5...3600, step: 15, label: "idle host power interval", unit: "seconds")
            }
            HStack {
                SButton("Reset all") {
                    policy = "balanced"; activeSecs = BackgroundActivity.defaultActive
                    idleSecs = BackgroundActivity.defaultIdle; healthSecs = BackgroundActivity.defaultHealth
                }
                Spacer()
                SButton("Done", prominent: true) { onDone() }
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func item<C: View>(_ title: String, _ detail: String, @ViewBuilder _ control: () -> C) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                Text(detail).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            control()
        }
    }
}

// ── Theme mix ──

/// Un thème peut servir au clair seulement, au sombre seulement ou aux deux.
enum ThemeMix {
    static let lightKey = "pref.appearance.themeLight"
    static let darkKey = "pref.appearance.themeDark"

    static func id(dark: Bool) -> String {
        let d = UserDefaults.standard
        let base = d.string(forKey: Pref.themeName) ?? AccentStore.fallbackID
        let half = d.string(forKey: dark ? darkKey : lightKey) ?? ""
        return half.isEmpty ? base : half
    }

    /// Vrai quand clair et sombre utilisent deux thèmes différents (libellé « Theme mix »).
    static var isMixed: Bool { id(dark: false) != id(dark: true) }

    /// Mode actuellement dessiné (pour l'accent courant).
    static var drawingDark: Bool {
        NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func use(_ id: String, light: Bool, dark: Bool) {
        let d = UserDefaults.standard
        if light && dark {
            d.removeObject(forKey: lightKey); d.removeObject(forKey: darkKey)
        } else {
            // La moitié non touchée garde son thème actuel.
            let keepLight = Self.id(dark: false), keepDark = Self.id(dark: true)
            d.set(light ? id : keepLight, forKey: lightKey)
            d.set(dark ? id : keepDark, forKey: darkKey)
        }
        d.set(id, forKey: Pref.themeName)
    }

    /// Libellés des réglages d'apparence modifiés listés par « Restore defaults ».
    static func changedLabels() -> [String] { isMixed ? ["Theme mix"] : [] }
}

// ── Import d'un thème ──

struct ThemeImportSheet: View {
    @Environment(\.colorScheme) private var scheme
    let existing: [CustomTheme]
    let onImport: (CustomTheme) -> Void
    let onClose: () -> Void
    @State private var json = ""
    @State private var error: String?
    @State private var updateExisting = false
    @State private var dropping = false

    static let sizeLimit = 512 * 1024

    private var parsed: CustomTheme? { Self.parse(json) }
    private var conflict: Bool { parsed.map { p in existing.contains { $0.name == p.name } } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a theme").font(.system(size: 16, weight: .semibold))
            VStack(spacing: 6) {
                LucideIcon(name: "upload", size: 18).foregroundStyle(SettingsColors.muted(scheme))
                Text("Drop Fondation or VS Code .json files").font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                Button("or import a file") { pick() }
                    .buttonStyle(.link).font(SFont.ui(12))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 18)
            .background(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4]))
                .foregroundStyle(dropping ? SettingsRootView.accent : SettingsColors.fieldBorder(scheme)))
            .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
                guard let p = providers.first else { return false }
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in read(url) }
                }
                return true
            }
            Text("Theme JSON").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            TextEditor(text: $json)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6).frame(height: 160).sField()
                .accessibilityLabel("Theme JSON")
            if conflict {
                Toggle("Update existing", isOn: $updateExisting).toggleStyle(.switch).controlSize(.small).font(SFont.ui(13))
            }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171)).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton("Add theme", prominent: true) { add() }.disabled(json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        read(url)
    }

    private func read(_ url: URL) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if size > Self.sizeLimit {
            let f = ByteCountFormatter()
            error = "That file is \(f.string(fromByteCount: Int64(size))). Theme files are only a few KB, so this one was not read (limit \(f.string(fromByteCount: Int64(Self.sizeLimit))))."
            return
        }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            error = "Could not read that file. Paste the JSON below instead."
            return
        }
        error = nil
        json = text
    }

    private func add() {
        guard var t = parsed else { error = "This is not a Fondation or VS Code theme file."; return }
        if conflict && !updateExisting {
            var n = 2
            var candidate = "\(t.name) copy"
            while existing.contains(where: { $0.name == candidate }) { candidate = "\(t.name) copy \(n)"; n += 1 }
            t.name = candidate
        }
        onImport(t)
        onClose()
    }

    /// Fondation : `{name, accent}` (accent nombre ou "#RRGGBB"). VS Code : `{name, type, colors}`.
    static func parse(_ text: String) -> CustomTheme? {
        // Les thèmes VS Code tolèrent les commentaires et les virgules finales.
        let cleaned = text.replacingOccurrences(of: #"(?m)^\s*//.*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #",(\s*[}\]])"#, with: "$1", options: .regularExpression)
        guard let data = cleaned.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        func hex(_ v: Any?) -> UInt32? {
            if let n = v as? NSNumber { return n.uint32Value }
            guard let s = v as? String else { return nil }
            let h = String(s.replacingOccurrences(of: "#", with: "").prefix(6))
            return h.count == 6 ? UInt32(h, radix: 16) : nil
        }
        if let colors = obj["colors"] as? [String: Any] {
            let accent = hex(colors["button.background"]) ?? hex(colors["focusBorder"]) ?? hex(colors["activityBarBadge.background"]) ?? 0x5D63E6
            let type = (obj["type"] as? String)?.lowercased()
            return CustomTheme(name: name, accent: accent,
                               appearance: type == "light" ? "light" : (type == nil ? nil : "dark"),
                               background: hex(colors["editor.background"]), foreground: hex(colors["editor.foreground"]),
                               border: hex(colors["panel.border"]))
        }
        return CustomTheme(name: name, accent: hex(obj["accent"]) ?? 0x5D63E6,
                           appearance: obj["appearance"] as? String,
                           background: hex(obj["background"]), foreground: hex(obj["foreground"]), border: hex(obj["border"]),
                           customCSS: obj["customCSS"] as? String)
    }
}

// ── Sélecteur de police ──

struct FontFamilyPicker: View {
    @Binding var family: String
    let placeholder: String
    let mono: Bool
    let label: String
    @State private var open = false
    @State private var query = ""

    private static func fixed(_ fam: String) -> Bool {
        NSFont(name: fam, size: 12)?.isFixedPitch ?? false
            || fam.localizedCaseInsensitiveContains("mono") || fam.localizedCaseInsensitiveContains("code")
    }

    private var families: [String] {
        NSFontManager.shared.availableFontFamilies.filter { (!mono || Self.fixed($0)) && (query.isEmpty || $0.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        Button { open.toggle() } label: {
            SDropdownLabel(text: family.isEmpty ? placeholder : family, width: 180)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                STextField(placeholder: "Search fonts", text: $query, width: nil) { choose(query) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        entry(placeholder) { family = ""; open = false }
                        let list = families
                        if list.isEmpty {
                            Text("No fonts found.").font(SFont.ui(12)).foregroundStyle(.secondary).padding(8)
                        }
                        ForEach(list, id: \.self) { f in entry(f) { choose(f) } }
                    }
                }
                .frame(height: 240)
            }
            .padding(8)
            .frame(width: 240)
        }
    }

    private func entry(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(SFont.ui(13)).lineLimit(1)
                Spacer()
                if (title == placeholder && family.isEmpty) || title == family { Image(systemName: "checkmark").font(.system(size: 10)) }
            }
            .padding(.horizontal, 8).frame(height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Nom saisi ou choisi : le code et le terminal gardent leur police si elle n'est pas à chasse fixe.
    private func choose(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, NSFontManager.shared.availableFontFamilies.contains(n) else { return }
        if mono && !Self.fixed(n) {
            ToastCenter.shared.show(.warning, n, description: "Code and terminal need a fixed-width font, so the current font was kept.")
            return
        }
        family = n
        open = false
    }
}

// ── Avis open source ──

struct OpenSourceLicensesSheet: View {
    @Environment(\.colorScheme) private var scheme
    let onClose: () -> Void
    struct Entry: Identifiable, Hashable { let id: Int; let name: String; let license: String; let notice: String }
    enum Phase { case loading, failed(String), loaded([Entry]) }
    @State private var phase: Phase = .loading
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Open source licenses").font(.system(size: 16, weight: .semibold))
                Spacer()
                SButton("Done") { onClose() }
            }
            switch phase {
            case .loading:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading open-source notices…").font(SFont.ui(13)) }
            case .failed(let why):
                VStack(alignment: .leading, spacing: 4) {
                    Text("Open-source notices are unavailable").font(SFont.ui(13, .medium))
                    Text(why).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
            case .loaded(let all):
                STextField(placeholder: "Search licenses", text: $query, width: nil).accessibilityLabel("Search licenses")
                let list = all.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.license.localizedCaseInsensitiveContains(query) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if list.isEmpty { Text("No licenses match that search.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)) }
                        ForEach(list) { e in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text(e.name).font(SFont.ui(13, .medium)); Spacer(); Text(e.license).font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme)) }
                                if !e.notice.isEmpty { Text(e.notice).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).textSelection(.enabled) }
                            }
                        }
                    }
                }
                .frame(height: 320)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { phase = await Self.load() }
    }

    /// `OpenSourceNotices.json` du bundle s'il existe, sinon la liste intégrée ; chaque entrée doit être un objet.
    static func load() async -> Phase {
        let data = Bundle.main.url(forResource: "OpenSourceNotices", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
            ?? Data(builtIn.utf8)
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return .failed("The notices file is not valid JSON.") }
        var out: [Entry] = []
        for (i, item) in arr.enumerated() {
            guard let o = item as? [String: Any] else { return .failed("License entry \(i + 1) is not an object.") }
            out.append(Entry(id: i, name: o["name"] as? String ?? "?", license: o["license"] as? String ?? "", notice: o["notice"] as? String ?? ""))
        }
        return .loaded(out)
    }

    static let builtIn = #"""
    [
     {"name":"T3 Code","license":"MIT","notice":"Parts are based on the MIT-licensed T3 Code source. Copyright (c) 2026 T3 Tools Inc. Fondation is an independent project, not affiliated with or endorsed by T3 Tools Inc."},
     {"name":"tokio","license":"MIT"},{"name":"axum","license":"MIT"},{"name":"tower-http","license":"MIT"},
     {"name":"serde","license":"MIT OR Apache-2.0"},{"name":"rusqlite","license":"MIT"},
     {"name":"SQLite","license":"Public domain"},{"name":"tantivy","license":"MIT"},
     {"name":"quinn","license":"MIT OR Apache-2.0"},{"name":"rmp-serde","license":"MIT"},
     {"name":"zstd","license":"MIT"},{"name":"parking_lot","license":"MIT OR Apache-2.0"},
     {"name":"uuid","license":"MIT OR Apache-2.0"},{"name":"thiserror","license":"MIT OR Apache-2.0"},
     {"name":"tracing","license":"MIT"},{"name":"Sparkle","license":"MIT"},
     {"name":"ONNX Runtime","license":"MIT","notice":"Copyright (c) Microsoft Corporation. Linked into fondationd for local memory search (not on Intel Macs)."},
     {"name":"ort","license":"MIT OR Apache-2.0"},{"name":"fastembed","license":"Apache-2.0"},
     {"name":"sqlite-vec","license":"MIT OR Apache-2.0","notice":"Copyright (c) Alex Garcia."},
     {"name":"multilingual-e5-small (model)","license":"MIT","notice":"Copyright (c) Microsoft Corporation. Downloaded from Hugging Face on first use, not shipped with Fondation."},
     {"name":"Lucide icons","license":"ISC"}
    ]
    """#
}

// ── Organisation ──

/// Chargée par la page About (`ManagedPolicyModel.shared.load`).
struct ManagedOrganizationRow: View {
    @State private var policy = ManagedPolicyModel.shared

    var body: some View {
        if let org = policy.organization {
            SRow("Organization", "This environment is managed by \(org). Some settings and features follow its policy.") {
                if let s = policy.summary?.supportUrl, let url = URL(string: s) {
                    SButton("Get help") { NSWorkspace.shared.open(url) }
                }
            }
        }
    }
}
