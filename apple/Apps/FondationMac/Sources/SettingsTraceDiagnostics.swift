import AppKit
import FondationKit
import SwiftUI

/// Settings/diagnostics « Trace Diagnostics » : lit les spans que le daemon écrit dans
/// logs/server.trace.ndjson (`/api/diagnostics/traces`). Failures, slow spans, span logs
/// (Show full message), top span names, Copy trace ID, Open logs folder, Refresh.
struct TraceDiagnosticsPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var diag: TraceDiagnostics?
    @State private var obs: ObservabilityState?
    @State private var loading = true
    @State private var copied: String?
    @State private var expanded: Set<String> = []
    @State private var openError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Trace Diagnostics").font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                SSmallButton("Open logs folder", icon: "folder-open") { openLogs() }
                    .accessibilityLabel("Open logs folder")
                SSmallButton("Refresh", icon: "refresh-cw") { Task { await load() } }
                    .accessibilityLabel("Refresh trace diagnostics")
            }
            if let openError { Text(openError).font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171)) }
            if let d = diag {
                if let e = d.error {
                    Text(e.message).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    stats(d)
                    if d.parseErrorCount > 0 {
                        Text("Some trace files could not be read, so diagnostics may be incomplete. ")
                            .font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF59E0B))
                    }
                    table("Latest Failures", empty: "No failed spans found.", headers: ["Span", "Cause", "Duration", "Ended", "Trace"],
                          rows: d.latestFailures.map { f in (f.id, [f.name, f.cause, ms(f.durationMs ?? 0), time(f.endedAt)], f.traceId) })
                    table("Most Common Failures", empty: loading ? "Loading failure groups..." : "No repeated failures found.", headers: ["Span", "Cause", "Count", "Last Seen", "Trace"],
                          rows: d.commonFailures.map { f in (f.id, [f.name, f.cause, "\(f.count ?? 0)", time(f.lastSeenAt)], f.traceId) })
                    table("Slowest Spans", empty: loading ? "Loading slow spans..." : "No spans found.", headers: ["Span", "Duration", "Ended", "Trace"],
                          rows: d.slowestSpans.map { s in (s.id, [s.name, ms(s.durationMs), time(s.endedAt)], s.traceId) })
                    logsTable(d)
                    table("Top Span Names", empty: "No spans found.", headers: ["Span", "Count", "Failures", "Avg", "Max"],
                          rows: d.topSpansByCount.map { s in (s.id, [s.name, "\(s.count)", "\(s.failureCount)", ms(s.averageDurationMs), ms(s.maxDurationMs)], nil) })
                }
            } else {
                Text(loading ? "Loading failures..." : "Couldn't read the trace diagnostics.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            }
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        async let d = store.fetchTraceDiagnostics()
        async let o = store.fetchObservability()
        diag = await d
        obs = await o
        loading = false
    }

    /// [HOST] : ouvre le dossier des logs du daemon local dans le Finder.
    private func openLogs() {
        guard let p = obs?.logsDirectoryPath else { openError = "Unable to open logs folder."; return }
        let url = URL(fileURLWithPath: p)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        openError = NSWorkspace.shared.open(url) ? nil : "Unable to open logs folder."
    }

    private func stats(_ d: TraceDiagnostics) -> some View {
        HStack(spacing: 24) {
            stat("Spans", "\(d.recordCount)", help: nil)
            stat("Failures", "\(d.failureCount)", help: nil)
            stat("Slow Spans", "\(d.slowSpanCount)", help: "Spans with a duration of \(ms(Double(d.slowSpanThresholdMs))) or longer.")
            if d.parseErrorCount > 0 { stat("Parse Errors", "\(d.parseErrorCount)", help: nil) }
            Spacer()
        }
        .padding(12).sField()
    }

    private func stat(_ k: String, _ v: String, help: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            Text(v).font(.system(size: 15, weight: .semibold, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
        }
        .help(help ?? "")
        .accessibilityElement(children: .combine)
    }

    private func table(_ title: String, empty: String, headers: [String], rows: [(String, [String], String?)]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { i, h in
                        Text(h).frame(maxWidth: i == 0 || (i == 1 && headers.count == 5 && headers[1] == "Cause") ? .infinity : 90, alignment: .leading)
                    }
                }
                .font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                .padding(.horizontal, 10).frame(height: 24)
                if rows.isEmpty {
                    Text(empty).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 26)
                }
                ForEach(rows, id: \.0) { r in
                    HStack(spacing: 8) {
                        ForEach(Array(r.1.enumerated()), id: \.offset) { i, c in
                            Text(c).lineLimit(1).truncationMode(.tail)
                                .font(i == 0 ? .system(size: 12, design: .monospaced) : SFont.ui(12))
                                .frame(maxWidth: i == 0 || (i == 1 && headers.count == 5 && headers[1] == "Cause") ? .infinity : 90, alignment: .leading)
                                .help(c)
                        }
                        if let t = r.2 { copyTrace(t) }
                    }
                    .foregroundStyle(SettingsColors.strong(scheme))
                    .padding(.horizontal, 10).frame(height: 26)
                }
            }
            .sField()
        }
    }

    private func logsTable(_ d: TraceDiagnostics) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Span Logs").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Level").frame(width: 50, alignment: .leading)
                    Text("Span").frame(width: 170, alignment: .leading)
                    Text("Message").frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                .padding(.horizontal, 10).frame(height: 24)
                if d.latestWarningAndErrorLogs.isEmpty {
                    Text("No warnings or errors found.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 26)
                }
                ForEach(d.latestWarningAndErrorLogs) { l in
                    let open = expanded.contains(l.id)
                    HStack(alignment: .top, spacing: 8) {
                        Text(l.level).font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(l.level == "ERROR" ? FStyle.hex(0xF87171) : FStyle.hex(0xF59E0B))
                            .frame(width: 50, alignment: .leading)
                        Text(l.spanName).font(.system(size: 12, design: .monospaced)).lineLimit(1).frame(width: 170, alignment: .leading)
                        Text(l.message).font(SFont.ui(12)).lineLimit(open ? nil : 1).truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        if l.message.count > 60 && !open {
                            Button("Show full message") { expanded.insert(l.id) }
                                .buttonStyle(.borderless).font(SFont.ui(11))
                                .accessibilityLabel("Show full message")
                        }
                        if !l.traceId.isEmpty { copyTrace(l.traceId) }
                    }
                    .foregroundStyle(SettingsColors.strong(scheme))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                }
            }
            .sField()
        }
    }

    private func copyTrace(_ id: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(id, forType: .string)
            copied = id
        } label: {
            Text(copied == id ? "Copied" : String(id.prefix(8)))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
                .frame(width: 70, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .help("Copy full trace ID")
        .accessibilityLabel(copied == id ? "Copied trace ID" : "Copy trace ID")
    }

    private func ms(_ v: Double) -> String {
        v >= 1000 ? String(format: "%.2f s", v / 1000) : String(format: "%.0f ms", v)
    }

    private func time(_ iso: String?) -> String {
        guard let iso, let d = ISO8601DateFormatter.withFractions.date(from: iso) else { return iso ?? "" }
        return d.formatted(date: .omitted, time: .standard)
    }
}

private extension ISO8601DateFormatter {
    nonisolated(unsafe) static let withFractions: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// « OpenTelemetry export » : Traces / Metrics / Logs endpoint, Test, Discard, Save.
struct OpenTelemetryExportPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var obs: ObservabilityState?
    @State private var draft = ObservabilitySettingsDTO()
    @State private var checks: [String: String] = [:]
    @State private var saving = false
    @State private var message: String?
    @State private var failed = false

    private struct Signal { let key: String; let label: String }
    private let signals = [Signal(key: "traces", label: "Traces endpoint"), Signal(key: "metrics", label: "Metrics endpoint"), Signal(key: "logs", label: "Logs endpoint")]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("OpenTelemetry export").font(SFont.ui(14, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            Text("Send traces, metrics, and logs to an OTLP HTTP receiver. Restart the server to apply. Environment variables override these settings.")
                .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(signals, id: \.key) { s in row(s) }
            if let message {
                Text(message).font(SFont.ui(12)).foregroundStyle(failed ? FStyle.hex(0xF87171) : SettingsColors.muted(scheme))
            }
            HStack {
                Spacer()
                SButton("Discard") { reset() }.disabled(!dirty || saving)
                SButton(saving ? "Saving…" : "Save", prominent: true) { Task { await save() } }.disabled(!dirty || saving)
            }
        }
        .task { await load() }
    }

    private var dirty: Bool { obs.map { $0.settings != draft } ?? false }

    private func binding(_ key: String) -> Binding<String> {
        switch key {
        case "traces": $draft.otlpTracesUrl
        case "metrics": $draft.otlpMetricsUrl
        default: $draft.otlpLogsUrl
        }
    }

    private func running(_ key: String) -> OtlpEndpointState? {
        switch key {
        case "traces": obs?.traces
        case "metrics": obs?.metrics
        default: obs?.logs
        }
    }

    private func row(_ s: Signal) -> some View {
        let run = running(s.key)
        let byEnv = run?.source == "environment"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(s.label).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme)).frame(width: 130, alignment: .leading)
                STextField(placeholder: "http://127.0.0.1:4318/v1/\(s.key)", text: binding(s.key), width: nil, mono: true)
                    .disabled(byEnv)
                    .accessibilityLabel(s.label)
                SSmallButton("Test") { Task { await test(s.key) } }
                    .disabled(binding(s.key).wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty || checks[s.key] == "Checking…")
                    .accessibilityLabel("Test \(s.label)")
                Text(checks[s.key] ?? "Not checked").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .frame(width: 150, alignment: .leading)
            }
            HStack(spacing: 6) {
                Color.clear.frame(width: 130, height: 1)
                if byEnv, let v = run?.variable {
                    Text("Set by environment").font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                        .padding(.horizontal, 6).padding(.vertical, 1).sField()
                        .help(v)
                }
                Text(run?.url.map { "Running: \($0)" } ?? "Running: Disabled")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }

    private func load() async {
        obs = await store.fetchObservability()
        if let o = obs { draft = o.settings }
    }

    private func reset() {
        if let o = obs { draft = o.settings }
        message = nil
    }

    private func test(_ key: String) async {
        checks[key] = "Checking…"
        let url = binding(key).wrappedValue.trimmingCharacters(in: .whitespaces)
        switch await store.checkOtlpEndpoint(signal: key, url: url) {
        case .accepted(let ms): checks[key] = "Connected · \(Int(ms.rounded())) ms"
        case .rejected(let status): checks[key] = "Rejected · HTTP \(status)"
        case .unreachable(let timedOut): checks[key] = timedOut ? "Timed out" : "Unreachable"
        case .invalid(let m): checks[key] = "Not checked"; message = m; failed = true
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        if let err = await store.saveObservabilitySettings(draft) {
            message = err
            failed = true
            return
        }
        failed = false
        message = "Saved. Restart the server to apply."
        let saved = draft
        obs = await store.fetchObservability()
        draft = saved
    }
}
