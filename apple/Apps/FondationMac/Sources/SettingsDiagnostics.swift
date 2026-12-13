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
                Text("Resource History").tag("history")
                Text("Traces").tag("traces")
                Text("OpenTelemetry").tag("otel")
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 480)
            switch tab {
            case "history": ResourceHistoryPanel(store: store)
            case "traces": ScrollView { TraceDiagnosticsPanel(store: store).padding(.trailing, 8) }.frame(height: 560)
            case "otel": OpenTelemetryExportPanel(store: store)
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
                    stat("Process count", "\(t.processes.count)")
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
            // Agit sur la machine : signal envoyé au processus.
            Button("SIGINT") { send("SIGINT") }
            Button("SIGKILL", role: .destructive) { send("SIGKILL") }
        } message: { Text("PID \(killing?.pid ?? 0) · \(killing?.command ?? "")") }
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
            error = await store.diagnosticsSignal(pid: p.pid, signal: sig)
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
                    chart("CPU", h.samples.map(\.cpu), fmt: { String(format: "%.1f%%", $0) })
                    chart("Memory", h.samples.map { Double($0.rssKb) }, fmt: { LiveProcessesPanel.mem(UInt64($0)) })
                    Text("Sampling every \(h.intervalSecs) s · \(h.samples.count) samples").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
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
}
