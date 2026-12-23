import SwiftUI
import UIKit
import FondationKit

// « Diagnostics » iOS (diagnostics/SettingsDiagnosticsRouteScreen.tsx, crash-log-model.ts,
// observability/ConnectionTracesSwitch.tsx). Les plantages au démarrage viennent de MetricKit
// (CrashDiagnosticsCollector, gardés sur l'appareil) au lieu du journal expo-updates.
// « Send crashes to your Mac » et « Send connection traces » envoient à l'environnement connecté
// (KV "diagnostics.*"), pas à une équipe externe : Fondation n'a pas de service cloud.

struct MSCrashRecord: Identifiable, Equatable {
    let timestamp: Date
    let description: String
    let frames: [String]
    let detail: String
    /// Several crashes can share a payload's timestamp: the id must not be the date.
    var key = UUID().uuidString
    var id: String { key }
}

enum MSCrashLog {
    enum State: Equatable { case loading, unavailable, ready([MSCrashRecord]) }

    /// Crashes kept on this device by CrashDiagnosticsCollector (MetricKit, started at launch), read
    /// off the main thread. Kept until there are more than `CrashDiagnosticsLog.maxRecords`.
    static func read() async -> State {
        await Task.detached(priority: .utility) { () -> State in
            .ready(CrashDiagnosticsLog.allRecords().map {
                MSCrashRecord(timestamp: $0.timestamp, description: $0.reason, frames: $0.frames, detail: $0.detail, key: $0.id)
            })
        }.value
    }

    static func report(_ records: [MSCrashRecord]) -> String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        let header = "Fondation \(v) (\(b))"
        if records.isEmpty { return "\(header)\nNo startup crashes recorded." }
        return ([header] + records.map { "\n--- \($0.timestamp.ISO8601Format()) ---\n\($0.detail)" }).joined(separator: "\n")
    }
}

struct MobileSettingsDiagnostics: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.crashReports") private var crashReports = true
    @AppStorage("fondation.mobile.connectionTraces") private var connectionTraces = false
    @State private var state: MSCrashLog.State = .loading
    @State private var copied = false
    @State private var tree: DiagProcessTree?
    @State private var lastTrace: String?

    private var records: [MSCrashRecord] { if case .ready(let r) = state { return r } else { return [] } }

    var body: some View {
        MSPage(spacing: 21) {
            VStack(alignment: .leading, spacing: 12) {
                MSSection("Crashes on your Mac", footer: "Startup crashes of this app go to the Mac it is connected to, and nowhere else. Never includes your messages or files.") {
                    MSSwitch(icon: "tray.and.arrow.up", label: "Send crashes to your Mac", hint: "Sends startup crash reports from this device to your connected environment, so its Diagnostics page lists them. Reports contain the app version and the crash details, never your messages or files.", isOn: Binding(get: { crashReports }, set: { v in
                        crashReports = v
                        if v { Task { await sendCrashes() } }
                    }))
                }
            }
            MobileDiagnosticsSharingSection(store: store)
            VStack(alignment: .leading, spacing: 12) {
                MSSection("Connection diagnostics", footer: "Never includes messages, files or credentials.") {
                    MSSwitch(icon: "point.3.connected.trianglepath.dotted", label: "Send connection traces", hint: "When the app connects to an environment, it sends that environment how long each step took, any error type, an ID for this app session, and the app version.", isOn: Binding(get: { connectionTraces }, set: { v in
                        connectionTraces = v
                        if v { Task { await trace() } }
                    }))
                    if connectionTraces, let lastTrace {
                        MSSeparator(icon: true)
                        MSRowLayout(icon: "timer", label: "Last connection", detail: lastTrace)
                    }
                }
            }
            MSSection("Startup crashes") {
                switch state {
                case .loading:
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Reading crash log…").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    }
                    .frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
                case .unavailable:
                    empty("exclamationmark.triangle", "Crash log unavailable", "Startup crash records are only kept in store and TestFlight builds.")
                case .ready(let r) where r.isEmpty:
                    empty("checkmark.circle", "No startup crashes", "Nothing has taken the app down during launch in the last 7 days.")
                case .ready(let r):
                    ForEach(Array(r.enumerated()), id: \.element.id) { i, rec in
                        VStack(alignment: .leading, spacing: 4) {
                            if i > 0 { MSSeparator().padding(.bottom, 8) }
                            Text(rec.timestamp.formatted(date: .abbreviated, time: .shortened)).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                            Text(rec.description).textFont(MSType.body).lineLimit(3)
                            ForEach(rec.frames.prefix(3), id: \.self) { f in
                                Text(f).textFont(12, design: .monospaced).foregroundStyle(MStyle.muted).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                MSSection("Actions", footer: "Read the report before sharing it.",
                          info: "Paste the report into a GitHub issue. It contains the app version, the crash reason, and the stack frames. Crash details can quote values from the app, so read it over before sharing.") {
                    MSActionRow(icon: copied ? "checkmark" : "doc.on.doc", label: copied ? "Copied" : "Copy crash report",
                                disabled: { if case .ready = state { return false } else { return true } }(), chevron: false) {
                        UIPasteboard.general.string = MSCrashLog.report(records)
                        Haptics.success()
                        copied = true
                    }
                }
            }
            if let t = tree {
                MSSection("Server processes") {
                    MSRowLayout(label: "Server PID", detail: String(t.serverPid))
                    MSSeparator()
                    MSRowLayout(label: "Process count", detail: "\(t.processes.count)")
                }
            }
        }
        .msPageChrome("Diagnostics")
        .task {
            // Réglages de test : crash-loading, crash-unavailable, crash-empty, crash-records.
            if MSTest.on("crash-loading") { return }
            state = MSTest.on("crash-unavailable") ? .unavailable : MSTest.on("crash-empty") ? .ready([])
                : MSTest.on("crash-records") ? .ready([MSCrashRecord(timestamp: Date().addingTimeInterval(-3_600), description: "Exception EXC_BAD_ACCESS",
                                                                     frames: ["Signal 11"], detail: "{\"exceptionType\":1,\"signal\":11}")])
                : await MSCrashLog.read()
            tree = await store.diagnosticsProcesses()
            if crashReports { await sendCrashes() }
            if connectionTraces { await trace() }
        }
    }

    private func empty(_ icon: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).glyphFont(28).foregroundStyle(MStyle.muted)
            Text(title).textFont(MSType.body)
            Text(detail).textFont(MSType.footnote).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 32)
        .accessibilityElement(children: .combine)
    }

    /// Envoie les plantages à l'environnement (KV "diagnostics.crash-reports").
    private func sendCrashes() async {
        guard crashReports, !records.isEmpty else { return }
        let rows = records.map { ["timestamp": $0.timestamp.ISO8601Format(), "description": $0.description] }
        if let d = try? JSONSerialization.data(withJSONObject: rows) { _ = await store.putKV("diagnostics.crash-reports", json: d) }
    }

    /// Mesure une connexion à l'environnement et l'envoie (KV "diagnostics.connection-traces").
    private func trace() async {
        let start = Date()
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/kv/diagnostics.connection-traces"))
        req.timeoutInterval = 10
        let result = try? await DaemonClient.shared.data(for: req)
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let code = (result?.1 as? HTTPURLResponse)?.statusCode ?? 0
        let error: String? = result == nil ? "unreachable" : nil
        lastTrace = error ?? "\(ms) ms"
        var rows = (result?.0).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        if code != 200 { rows = [] }
        rows.append(["session": MSSession.id, "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
                     "connect_ms": ms, "error": error ?? NSNull(), "at": Date().ISO8601Format()])
        if let d = try? JSONSerialization.data(withJSONObject: Array(rows.suffix(50))) { _ = await store.putKV("diagnostics.connection-traces", json: d) }
    }
}

enum MSSession { static let id = UUID().uuidString }
