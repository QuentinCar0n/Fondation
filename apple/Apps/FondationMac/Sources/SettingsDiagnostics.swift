import SwiftUI
import FondationKit

/// Diagnostics de T3 (settings/diagnostics) : « Live Processes » (arbre des descendants du serveur, Kill → SIGINT / SIGKILL)
/// et « Resource History » (période, Refresh, CPU et mémoire échantillonnés par le serveur).
struct DiagnosticsPanels: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var tab = ProcessInfo.processInfo.environment["FONDATION_DIAG_TAB"] ?? "processes"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Diagnostics section", selection: $tab) {
                Text("Processes").tag("processes")
                Text("Resource monitor").tag("monitor")
                Text("Resource History").tag("history")
                Text("Traces").tag("traces")
                Text("OpenTelemetry").tag("otel")
                Text("Crashes").tag("crashes")
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 600)
            if !store.isConnected {
                Text("Connect an environment to see diagnostics.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            }
            switch tab {
            case "monitor": ScrollView { ResourceMonitorPanel(store: store).padding(.trailing, 8) }.frame(height: 620)
            case "history": ResourceHistoryPanel(store: store)
            case "traces": ScrollView { TraceDiagnosticsPanel(store: store).padding(.trailing, 8) }.frame(height: 560)
            case "otel": OpenTelemetryExportPanel(store: store)
            case "crashes": VStack(alignment: .leading, spacing: 12) { DiagnosticsSharingControls(store: store); CrashReportsPanel() }
            default: LiveProcessesPanel(store: store)
            }
        }
    }
}

struct LiveProcessesPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var tree: DiagProcessTree?
    @State private var loaded = false
    @State private var collapsed: Set<UInt32> = []
    @State private var killing: DiagProcess?
    @State private var confirmKill: DiagProcess?
    @State private var error: String?

    private struct Row: Identifiable { let p: DiagProcess; let depth: Int; let hasKids: Bool; var id: UInt32 { p.pid } }

    /// Lignes à plat, parents avant enfants, en sautant les sous-arbres repliés.
    private var rows: [Row] {
        guard let t = tree else { return [] }
        let kids = Dictionary(grouping: t.processes, by: \.ppid)
        var out: [Row] = []
        func add(_ parent: UInt32, _ depth: Int) {
            for p in (kids[parent] ?? []).sorted(by: { $0.pid < $1.pid }) {
                out.append(Row(p: p, depth: depth, hasKids: kids[p.pid] != nil))
                if !collapsed.contains(p.pid) { add(p.pid, depth + 1) }
            }
        }
        add(t.serverPid, 0)
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Live Processes").font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                SSmallButton("Refresh", icon: "refresh-cw") { Task { await load() } }
                    .accessibilityLabel("Refresh process diagnostics")
            }
            if let t = tree {
                HStack(spacing: 18) {
                    stat("Server PID", String(t.serverPid))
                    stat("Child Processes", "\(t.processes.count)")
                    stat("Current CPU", String(format: "%.1f%%", t.processes.map(\.cpu).reduce(0, +)))
                    stat("Resident memory", Self.mem(t.processes.map(\.rssKb).reduce(0, +)))
                }
            }
            if !loaded {
                Text("Loading live processes...").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            } else if rows.isEmpty {
                Text("No live descendant processes found.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            } else {
                header
                ScrollView {
                    LazyVStack(spacing: 0) { ForEach(rows) { row($0) } }
                }
                .frame(maxHeight: 320)
            }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.hex(0xF87171)) }
        }
        .task { await load() }
        .confirmationDialog("Kill \(killing.map { Self.name($0.command) } ?? "")?", isPresented: Binding(get: { killing != nil }, set: { if !$0 { killing = nil } }), titleVisibility: .visible) {
            // Agit sur la machine : signal envoyé au processus. SIGKILL demande une seconde confirmation (T3).
            Button("SIGINT") { send("SIGINT") }
            Button("SIGKILL", role: .destructive) { confirmKill = killing; killing = nil }
        } message: { Text("PID \(killing?.pid ?? 0) · \(killing?.command ?? "")") }
        .alert("Send SIGKILL to process \(confirmKill?.pid ?? 0)? This cannot be handled by the process.", isPresented: Binding(get: { confirmKill != nil }, set: { if !$0 { confirmKill = nil } })) {
            Button("Cancel", role: .cancel) { confirmKill = nil }
            Button("SIGKILL", role: .destructive) { killing = confirmKill; confirmKill = nil; send("SIGKILL") }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Process").frame(maxWidth: .infinity, alignment: .leading)
            Text("PID").frame(width: 64, alignment: .trailing)
            Text("CPU").frame(width: 56, alignment: .trailing)
            Text("Memory").frame(width: 76, alignment: .trailing)
            Spacer().frame(width: 44)
        }
        .font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme))
    }

    private func row(_ r: Row) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Spacer().frame(width: CGFloat(r.depth) * 14)
                if r.hasKids {
                    Button { if collapsed.contains(r.p.pid) { collapsed.remove(r.p.pid) } else { collapsed.insert(r.p.pid) } } label: {
                        LucideIcon(name: "chevron-right", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                            .rotationEffect(.degrees(collapsed.contains(r.p.pid) ? 0 : 90)).frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(collapsed.contains(r.p.pid) ? "Expand \(Self.name(r.p.command))" : "Collapse \(Self.name(r.p.command))")
                } else { Spacer().frame(width: 14) }
                Text(Self.name(r.p.command)).font(SFont.ui(12)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
                    .help(r.p.command)
                    .accessibilityLabel("Child process \(Self.name(r.p.command))")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: String(r.p.pid)).frame(width: 64, alignment: .trailing)
            Text(String(format: "%.1f%%", r.p.cpu)).frame(width: 56, alignment: .trailing)
            Text(Self.mem(r.p.rssKb)).frame(width: 76, alignment: .trailing)
            SSmallButton("Kill") { killing = r.p }.frame(width: 44)
                .accessibilityLabel("Kill \(Self.name(r.p.command))")
        }
        .font(.system(size: 12, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
        .frame(height: 26)
    }

    private func stat(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Text(v).font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
        }
    }

    private func load() async {
        tree = await store.diagnosticsProcesses()
        loaded = true
    }

    private func send(_ sig: String) {
        guard let p = killing else { return }
        killing = nil
        Task {
            if let e = await store.diagnosticsSignal(pid: p.pid, signal: sig) {
                // T3 : 404 = le processus n'est plus un enfant du serveur.
                error = e.contains("already have exited") ? "Process already exited. \(e)" : (e.isEmpty ? "Failed to send \(sig)." : "Could not send \(sig). \(e)")
            } else {
                error = nil
            }
            await load()
        }
    }

    static func name(_ command: String) -> String {
        let first = command.split(separator: " ").first.map(String.init) ?? command
        return (first as NSString).lastPathComponent
    }

    static func mem(_ kb: UInt64) -> String {
        kb >= 1024 * 1024 ? String(format: "%.1f GB", Double(kb) / 1_048_576) : String(format: "%.0f MB", Double(kb) / 1024)
    }
}

struct ResourceHistoryPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var period = "900"
    @State private var history: DiagResourceHistory?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Resource History").font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                SPicker(value: $period, options: [("300", "Last 5 minutes"), ("900", "Last 15 minutes"), ("3600", "Last hour")], width: 160, label: "Resource history period")
                SSmallButton("Refresh", icon: "refresh-cw") { Task { await load() } }
                    .accessibilityLabel("Refresh resource history")
            }
            Text("In-memory process samples retained by the server. The server samples only while diagnostics is open, and this resets when the server restarts.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            if let h = history {
                if h.samples.isEmpty {
                    Text("Collecting process resource samples...").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    HStack(spacing: 18) {
                        stat("CPU Time", cpuTime(h))
                        stat("Samples", "\(h.samples.count)")
                        stat("Interval", h.intervalSecs > 0 ? "\(h.intervalSecs) s" : "On demand")
                    }
                    chart("CPU", h.samples.map(\.cpu), fmt: { String(format: "%.1f%%", $0) })
                    buckets(h)
                    chart("Memory", h.samples.map { Double($0.rssKb) }, fmt: { LiveProcessesPanel.mem(UInt64($0)) })
                    Text("Sampling every \(h.intervalSecs) seconds").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                }
            } else {
                Text("Collecting process resource samples...").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            }
        }
        .task(id: period) {
            // Rafraîchit tant que le panneau est ouvert (le serveur échantillonne toutes les 5 s).
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func chart(_ title: String, _ values: [Double], fmt: (Double) -> String) -> some View {
        let peak = values.max() ?? 0
        let avg = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                Text("Average \(fmt(avg)) · Peak \(fmt(peak))").font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
            }
            Canvas { ctx, size in
                guard values.count > 1, peak > 0 else { return }
                var path = Path()
                for (i, v) in values.enumerated() {
                    let pt = CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1), y: size.height * (1 - CGFloat(v / peak)))
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                ctx.stroke(path, with: .color(SettingsColors.switchOn), lineWidth: 1.5)
            }
            .frame(height: 56)
            .padding(6).sField()
            .accessibilityLabel("\(title) timeline")
        }
    }

    private func load() async {
        history = await store.diagnosticsResources(windowSecs: Int(period) ?? 900)
    }

    private func stat(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Text(v).font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
        }
        .accessibilityElement(children: .combine)
    }

    /// T3 : temps CPU actif approché sur la fenêtre (somme de CPU % × intervalle).
    private func cpuTime(_ h: DiagResourceHistory) -> String {
        let secs = h.samples.map(\.cpu).reduce(0, +) / 100 * Double(max(h.intervalSecs, 1))
        return secs < 60 ? String(format: "%.1f s", secs) : String(format: "%.1f min", secs / 60)
    }

    /// T3 ProcessResourceHistoryChart : barres moyenne / pic par tranche (30 s à 5 min selon la fenêtre).
    private func buckets(_ h: DiagResourceHistory) -> some View {
        let window = Int(period) ?? 900
        let bucketMs: Int64 = window <= 300 ? 30_000 : window <= 900 ? 60_000 : 300_000
        let groups = Dictionary(grouping: h.samples) { $0.tMs / bucketMs }.sorted { $0.key < $1.key }.map { $0.value.map(\.cpu) }
        let top = max(1, groups.compactMap { $0.max() }.max() ?? 1)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("CPU average").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                Spacer()
                Text("Peak").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(groups.enumerated()), id: \.offset) { _, g in
                    let avg = g.reduce(0, +) / Double(max(g.count, 1)), peak = g.max() ?? 0
                    let avgText = String(format: "%.1f", avg), peakText = String(format: "%.1f", peak)
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2).fill(SettingsColors.strong(scheme).opacity(0.15)).frame(height: max(2, 56 * peak / top))
                        RoundedRectangle(cornerRadius: 2).fill(SettingsColors.strong(scheme).opacity(0.6)).frame(height: max(2, 56 * avg / top))
                    }
                    .frame(maxWidth: .infinity)
                    .help("CPU avg \(avgText)%, CPU peak \(peakText)%")
                    .accessibilityLabel("Average CPU \(avgText)%, peak CPU \(peakText)%")
                }
            }
            .frame(height: 60).padding(6).sField()
        }
    }
}

/// Crashes of this app on this Mac: MetricKit diagnostics kept locally (CrashDiagnosticsCollector)
/// and the app's own reports in ~/Library/Logs/DiagnosticReports. Uploaded only when "Share crash
/// reports" is on (DiagnosticsSharingControls); "Copy report" puts a plain-text report on the
/// clipboard for the user to read and share.
struct CrashReportsPanel: View {
    @Environment(\.colorScheme) private var scheme
    @State private var records: [CrashDiagnosticRecord]?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SMuted("Kept on this Mac unless Share crash reports is on. Never includes your messages or files.")
                Spacer()
                SButton(copied ? "Copied" : "Copy report", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    SettingsShell.copy(CrashDiagnosticsLog.report(records ?? []))
                    copied = true
                }
                .disabled(records == nil)
            }
            if let records {
                if records.isEmpty {
                    SMuted("No crashes recorded in the last 30 days.")
                        .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(records) { r in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(r.timestamp.formatted(date: .abbreviated, time: .shortened) + " · \(r.appVersion) (\(r.build))")
                                        .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                                    Text(r.reason).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                                        .lineLimit(2).textSelection(.enabled)
                                    ForEach(Array(r.frames.prefix(4).enumerated()), id: \.offset) { _, f in
                                        SMuted(f, mono: true).lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8).sField()
                            }
                        }
                        .padding(.trailing, 8)
                    }
                    .frame(height: 520)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: CrashDiagnosticsLog.changed)) { _ in Task { await reload() } }
    }

    private func reload() async {
        // Files are read off the main thread.
        records = await Task.detached(priority: .utility) { CrashDiagnosticsLog.allRecords() }.value
    }
}
