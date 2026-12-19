import AppKit
import FondationKit
import SwiftUI

// Parité T3 des réglages système (diagnostics, intégrations, projets, stockage, secrets, outils).

// MARK: - Diagnostics > Resource monitor (T3 ResourceTelemetryDiagnostics)

struct TelemetrySnapshot: Decodable {
    struct Aggregate: Decodable {
        let currentCpuPercent: Double
        let currentRssBytes: Int64
        let peakRssBytes: Int64
        let cpuTimeMs: Int64
        let processCount: Int
        let processStarts: Int
        let processExits: Int
        let ioReadBytes: Int64
        let ioWriteBytes: Int64
        let ioReadBytesPerSecond: Double
        let ioWriteBytesPerSecond: Double
    }
    struct Proc: Decodable, Identifiable {
        var id: UInt32 { pid }
        let pid: UInt32
        let ppid: UInt32
        let command: String
        let category: String
        let cpuPercent: Double
        let rssBytes: Int64
        let cpuTimeMs: Int64
        let ioReadBytes: Int64
        let ioWriteBytes: Int64
        let ioReadBytesPerSecond: Double
        let ioWriteBytesPerSecond: Double
    }
    struct Health: Decodable {
        struct Source: Decodable { let status: String }
        let native: Source
        let collectionDurationMicros: Int64
        let scannedProcessCount: Int
        let retainedProcessCount: Int
        let inaccessibleProcessCount: Int
        let restartCount: Int
    }
    struct Power: Decodable {
        let onBattery: String
        let lowPowerMode: String
        let idle: String
        let idleSeconds: Double?
        let locked: String
        let suspended: Bool
        let thermalState: String
    }
    let readAt: Int64
    let aggregate: Aggregate
    let processes: [Proc]
    let health: Health
    let power: Power?
    let speedLimitPercent: Int?
}

enum TelemetryFormat {
    static func bytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .memory) }
    static func rate(_ b: Double) -> String { "\(bytes(Int64(b)))/s" }
    static func cpuTime(_ ms: Int64) -> String {
        let s = Double(ms) / 1000
        if s < 60 { return String(format: "%.1fs", s) }
        if s < 3600 { return String(format: "%.0fm %.0fs", (s / 60).rounded(.down), s.truncatingRemainder(dividingBy: 60)) }
        return String(format: "%.0fh %.0fm", (s / 3600).rounded(.down), (s / 60).truncatingRemainder(dividingBy: 60))
    }
    static func category(_ c: String) -> String {
        ["server": "Server", "provider": "Provider", "terminal": "Terminal", "backendChild": "Backend child"][c] ?? "Unknown"
    }
}

struct ResourceMonitorPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var snap: TelemetrySnapshot?
    @State private var error: String?
    @State private var loading = false
    @State private var retrying = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            monitor
            host
            table
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var monitor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Resource monitor").font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                if let s = snap {
                    badge("Native", ok: s.health.native.status == "ok")
                    Text(T3.relative(s.readAt)).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    Text("Waiting for sample").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                }
                SIconButton(icon: "refresh-cw", label: "Refresh resource telemetry") { Task { await refresh() } }
                    .help("Refresh telemetry snapshot").disabled(loading)
            }
            Text("Live native counters for the server, providers, terminals, and the monitor itself.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            Text(snap == nil ? "Sampling every ..." : "On demand").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            let a = snap?.aggregate
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), spacing: 12) {
                tile("Current CPU", a.map { String(format: "%.1f%%", $0.currentCpuPercent) }, a.map { "\(TelemetryFormat.cpuTime($0.cpuTimeMs)) observed CPU time" })
                tile("Resident memory", a.map { TelemetryFormat.bytes($0.currentRssBytes) }, a.map { "\(TelemetryFormat.bytes($0.peakRssBytes)) combined process peaks" })
                tile("Process count", a.map { "\($0.processCount)" }, a.map { "\($0.processStarts) starts · \($0.processExits) exits" })
                tile("Read throughput", a.map { TelemetryFormat.rate($0.ioReadBytesPerSecond) }, a.map { "\(TelemetryFormat.bytes($0.ioReadBytes)) observed" })
                tile("Write throughput", a.map { TelemetryFormat.rate($0.ioWriteBytesPerSecond) }, a.map { "\(TelemetryFormat.bytes($0.ioWriteBytes)) observed" })
                tile("CPU speed limit", snap.map { $0.speedLimitPercent.map { "\($0)%" } ?? "Unknown" }, snap?.power.map { "\($0.thermalState) thermal state" })
            }
            .padding(12).sField()
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.hex(0xF87171)) }
        }
    }

    private var host: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Host & collection").font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                if snap == nil || snap?.health.native.status != "ok" || error != nil {
                    SSmallButton(retrying ? "Working…" : "Retry monitor", icon: "refresh-cw") { retry() }.disabled(retrying)
                }
            }
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Host state").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    if let p = snap?.power {
                        detail("Power source", tri(p.onBattery, "Battery", "External power"))
                        detail("Low power mode", tri(p.lowPowerMode, "Enabled", "Disabled"))
                        detail("Idle", tri(p.idle, "Idle", "Active") + (p.idleSeconds.map { " · \(Int($0.rounded()))s" } ?? ""))
                        detail("Session", p.suspended ? "Suspended" : tri(p.locked, "Locked", "Unlocked"))
                        detail("Thermal", p.thermalState)
                    } else {
                        Text("Waiting for sample").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Collection health").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    if let h = snap?.health {
                        detail("Native process monitor", h.native.status == "ok" ? "Healthy" : "Checked unavailable")
                        detail("Collection time", "\(h.collectionDurationMicros / 1000) ms")
                        detail("Process scan", "\(h.retainedProcessCount)/\(h.scannedProcessCount) retained")
                        detail("Inaccessible", "\(h.inaccessibleProcessCount)")
                        detail("Restarts", "\(h.restartCount)")
                    } else {
                        Text("Waiting for collector health.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12).sField()
        }
    }

    private var table: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Live process tree").font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                Text("Identity: PID + start time").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            }
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("Process").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Category").frame(width: 90, alignment: .leading)
                    Text("CPU").frame(width: 50, alignment: .trailing)
                    Text("CPU Time").frame(width: 70, alignment: .trailing)
                    Text("Memory").frame(width: 70, alignment: .trailing)
                    Text("Read/s").frame(width: 70, alignment: .trailing)
                    Text("Write/s").frame(width: 70, alignment: .trailing)
                    Text("Read Total").frame(width: 76, alignment: .trailing)
                    Text("Write Total").frame(width: 76, alignment: .trailing)
                    Text("PID").frame(width: 56, alignment: .trailing)
                }
                .font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme)).padding(.horizontal, 10).frame(height: 24)
                if let s = snap {
                    ForEach(s.processes) { p in
                        HStack(spacing: 6) {
                            Text(LiveProcessesPanel.name(p.command)).lineLimit(1).help(p.command).frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityLabel(p.category == "server" ? "Root process \(LiveProcessesPanel.name(p.command))" : "Child process \(LiveProcessesPanel.name(p.command))")
                            Text(TelemetryFormat.category(p.category)).frame(width: 90, alignment: .leading)
                            Text(String(format: "%.1f%%", p.cpuPercent)).frame(width: 50, alignment: .trailing)
                            Text(TelemetryFormat.cpuTime(p.cpuTimeMs)).frame(width: 70, alignment: .trailing)
                            Text(TelemetryFormat.bytes(p.rssBytes)).frame(width: 70, alignment: .trailing)
                            Text(TelemetryFormat.rate(p.ioReadBytesPerSecond)).frame(width: 70, alignment: .trailing)
                            Text(TelemetryFormat.rate(p.ioWriteBytesPerSecond)).frame(width: 70, alignment: .trailing)
                            Text(TelemetryFormat.bytes(p.ioReadBytes)).frame(width: 76, alignment: .trailing)
                            Text(TelemetryFormat.bytes(p.ioWriteBytes)).frame(width: 76, alignment: .trailing)
                            Text(verbatim: String(p.pid)).frame(width: 56, alignment: .trailing)
                        }
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
                        .padding(.horizontal, 10).frame(height: 24)
                    }
                } else {
                    Text("Waiting for the native process monitor.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).padding(10)
                }
            }
            .sField()
        }
    }

    private func tile(_ label: String, _ value: String?, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Text(value ?? "...").font(.system(size: 15, weight: .semibold, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
            if let detail { Text(detail).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1) }
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            Spacer()
            Text(v).font(SFont.ui(12)).foregroundStyle(SettingsColors.strong(scheme))
        }
    }

    private func badge(_ t: String, ok: Bool) -> some View {
        Text(t).font(SFont.ui(11, .medium)).padding(.horizontal, 6).frame(height: 18)
            .foregroundStyle(ok ? T3.hex(0x00D492) : T3.hex(0xF59E0B))
            .background(RoundedRectangle(cornerRadius: 4).fill((ok ? T3.hex(0x00BC7D) : T3.hex(0xF59E0B)).opacity(0.12)))
    }

    private func tri(_ v: String, _ yes: String, _ no: String) -> String { v == "true" ? yes : v == "false" ? no : "Unknown" }

    private func refresh() async {
        loading = true
        defer { loading = false }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/diagnostics/telemetry"))
        req.timeoutInterval = 10
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
              let s = try? JSONDecoder().decode(TelemetrySnapshot.self, from: d) else {
            // Échec réseau : on garde le dernier relevé affiché.
            error = "The resource monitor did not answer."
            return
        }
        snap = s
        error = nil
    }

    private func retry() {
        retrying = true
        Task {
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/diagnostics/telemetry/restart"))
            req.httpMethod = "POST"
            let ok = ((try? await DaemonClient.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
            retrying = false
            if ok { await refresh() } else { error = "Could not restart resource monitor. The resource monitor retry failed." }
        }
    }
}

// ── Reset avec infobulle distincte (T3 `SettingResetButton` ariaLabel + tooltip) ──

struct SResetTip: View {
    @Environment(\.colorScheme) private var scheme
    let changed: Bool
    let label: String
    let tooltip: String
    let action: () -> Void
    init(_ changed: Bool, label: String, tooltip: String, action: @escaping () -> Void) {
        self.changed = changed
        self.label = label
        self.tooltip = tooltip
        self.action = action
    }
    var body: some View {
        if changed {
            Button(action: action) {
                LucideIcon(name: "rotate-ccw", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltip)
            .accessibilityLabel(label)
        }
    }
}

/// Écrit un réglage dans le KV du daemon et signale l'échec par un toast (T3 « X not saved »).
@MainActor enum SettingSave {
    static func put(_ store: FondationStoreViewModel, _ key: String, _ value: some Encodable, failure title: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        Task {
            let code = await store.putKVStatus(key, json: data)
            if code == 0 || code >= 400 {
                ToastCenter.shared.show(.error, title, description: code == 0 ? "Could not reach the server" : "The server refused the change (\(code)).")
            }
        }
    }
}
