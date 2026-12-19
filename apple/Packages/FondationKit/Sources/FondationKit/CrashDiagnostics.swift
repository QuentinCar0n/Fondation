import Foundation
#if canImport(MetricKit)
@preconcurrency import MetricKit
#endif

/// One crash of this app, as the system reported it (MetricKit `MXCrashDiagnostic`, or on macOS
/// the app's own `.ips` report). Kept on this device, redacted; uploaded only when the user turned
/// on "Share crash reports" (DiagnosticsSharing). Settings > Diagnostics lists them, copies a
/// report and exports a diagnostics zip (DiagnosticsExport).
public struct CrashDiagnosticRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let timestamp: Date
    public let appVersion: String
    public let build: String
    /// "SIGABRT (Abort trap: 6)", "Namespace SIGNAL, Code 0x6"...
    public let reason: String
    /// Top of the crashed thread, innermost first ("SwiftUICore +0x1234" or a symbol name).
    public let frames: [String]
    /// The raw diagnostic, for the copied report.
    public let detail: String
    /// "metrickit" or "ips".
    public let source: String

    public init(id: String, timestamp: Date, appVersion: String, build: String, reason: String,
                frames: [String], detail: String, source: String) {
        self.id = id
        self.timestamp = timestamp
        self.appVersion = appVersion
        self.build = build
        self.reason = reason
        self.frames = frames
        self.detail = detail
        self.source = source
    }
}

/// Reads, parses and stores crash diagnostics. Pure functions take their folder, so tests never
/// touch the app's own data.
public enum CrashDiagnosticsLog {
    public static let maxRecords = 50
    public static let changed = Notification.Name("fondation.crashDiagnostics.changed")

    /// `Application Support/<bundle id>/Diagnostics/crashes`: per bundle id, so a test build never
    /// mixes with the installed app.
    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let app = Bundle.main.bundleIdentifier ?? "FondationKit"
        return base.appendingPathComponent(app, isDirectory: true)
            .appendingPathComponent("Diagnostics", isDirectory: true)
            .appendingPathComponent("crashes", isDirectory: true)
    }

    static let queue = DispatchQueue(label: "fondation.crash-diagnostics", qos: .utility)

    /// Stored records, newest first. Unreadable files are skipped.
    public static func load(from dir: URL = defaultDirectory) -> [CrashDiagnosticRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(CrashDiagnosticRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.timestamp > $1.timestamp }
    }

    /// Writes the records not stored yet, then keeps the newest `maxRecords`. Returns how many were new.
    @discardableResult
    public static func save(_ records: [CrashDiagnosticRecord], to dir: URL = defaultDirectory) -> Int {
        guard !records.isEmpty else { return 0 }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var added = 0
        for r in records {
            let url = dir.appendingPathComponent("\(r.id).json")
            guard !fm.fileExists(atPath: url.path), let data = try? encoder.encode(r) else { continue }
            if (try? data.write(to: url, options: .atomic)) != nil { added += 1 }
        }
        let all = load(from: dir)
        for old in all.dropFirst(maxRecords) {
            try? fm.removeItem(at: dir.appendingPathComponent("\(old.id).json"))
        }
        return added
    }

    public static func clear(_ dir: URL = defaultDirectory) {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: MetricKit JSON

    /// A record from `MXCrashDiagnostic.jsonRepresentation()`. Nil when the JSON is not a diagnostic.
    public static func record(fromDiagnosticJSON json: Data, timestamp: Date,
                              fallbackVersion: String = appVersion, fallbackBuild: String = appBuild) -> CrashDiagnosticRecord? {
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        let meta = obj["diagnosticMetaData"] as? [String: Any] ?? [:]
        guard !meta.isEmpty || obj["callStackTree"] != nil else { return nil }
        let signal = (meta["signal"] as? NSNumber)?.intValue
        var reason = (meta["terminationReason"] as? String) ?? ""
        if reason.isEmpty {
            if let signal { reason = signalName(signal) }
            if let ex = (meta["exceptionType"] as? NSNumber)?.intValue {
                reason += reason.isEmpty ? "Exception \(ex)" : " (exception \(ex))"
            }
        } else if let signal {
            reason = "\(signalName(signal)), \(reason)"
        }
        if reason.isEmpty { reason = "Crash" }
        let detail = String(decoding: json, as: UTF8.self)
        return CrashDiagnosticRecord(
            id: stableID("\(Int(timestamp.timeIntervalSince1970))|\(detail)"),
            timestamp: timestamp,
            appVersion: meta["appVersion"] as? String ?? fallbackVersion,
            build: meta["appBuildVersion"] as? String ?? fallbackBuild,
            reason: reason,
            frames: topFrames(callStackTree: obj["callStackTree"]),
            detail: detail,
            source: "metrickit")
    }

    /// Innermost frames of the attributed (crashed) thread: MetricKit nests callers in `subFrames`.
    public static func topFrames(callStackTree: Any?, limit: Int = 8) -> [String] {
        guard let tree = callStackTree as? [String: Any],
              let stacks = tree["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return [] }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        var frame = (stack["callStackRootFrames"] as? [[String: Any]])?.first
        var out: [String] = []
        while let f = frame, out.count < limit {
            let binary = f["binaryName"] as? String ?? "?"
            if let offset = (f["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value {
                out.append("\(binary) +0x\(String(offset, radix: 16))")
            } else {
                out.append(binary)
            }
            frame = (f["subFrames"] as? [[String: Any]])?.first
        }
        return out
    }

    // MARK: macOS crash reports (.ips)

    /// A record from a macOS `.ips` crash report (first line: JSON header, rest: JSON body).
    public static func record(fromIPS text: String) -> CrashDiagnosticRecord? {
        guard let newline = text.firstIndex(of: "\n"),
              let header = try? JSONSerialization.jsonObject(with: Data(text[..<newline].utf8)) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any]
        else { return nil }
        let exception = body["exception"] as? [String: Any] ?? [:]
        let termination = body["termination"] as? [String: Any] ?? [:]
        var parts: [String] = []
        if let type = exception["type"] as? String { parts.append(type) }
        if let signal = exception["signal"] as? String { parts.append(signal) }
        if let indicator = termination["indicator"] as? String { parts.append(indicator) }
        if let asi = body["asi"] as? [String: [String]], let first = asi.values.first?.first { parts.append(first) }
        var frames: [String] = []
        if let threads = body["threads"] as? [[String: Any]], let images = body["usedImages"] as? [[String: Any]] {
            let faulting = (body["faultingThread"] as? NSNumber)?.intValue ?? 0
            let thread: [String: Any]? = threads.indices.contains(faulting) ? threads[faulting] : threads.first
            for f in (thread?["frames"] as? [[String: Any]] ?? []).prefix(12) {
                let index = (f["imageIndex"] as? NSNumber)?.intValue ?? -1
                let image = images.indices.contains(index) ? images[index]["name"] as? String ?? "?" : "?"
                if let symbol = f["symbol"] as? String {
                    frames.append("\(image) \(symbol)")
                } else {
                    let offset = (f["imageOffset"] as? NSNumber)?.uint64Value ?? 0
                    frames.append("\(image) +0x\(String(offset, radix: 16))")
                }
            }
        }
        let stamp = (header["timestamp"] as? String).flatMap(parseIPSDate) ?? Date(timeIntervalSince1970: 0)
        return CrashDiagnosticRecord(
            id: (header["incident_id"] as? String) ?? stableID(text),
            timestamp: stamp,
            appVersion: header["app_version"] as? String ?? "",
            build: header["build_version"] as? String ?? "",
            reason: parts.isEmpty ? "Crash" : parts.joined(separator: ", "),
            frames: frames,
            detail: text,
            source: "ips")
    }

    #if os(macOS)
    /// This app's own crash reports in `~/Library/Logs/DiagnosticReports`, newest first, read only.
    /// They show at once, where MetricKit delivers on macOS at most once a day.
    public static func localCrashReports(processName: String = ProcessInfo.processInfo.processName,
                                         folder: URL? = nil, maxAge: TimeInterval = 30 * 86_400,
                                         limit: Int = 20) -> [CrashDiagnosticRecord] {
        let dir = folder ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
        let cutoff = Date().addingTimeInterval(-maxAge)
        let mine = files.filter { $0.pathExtension == "ips" && $0.lastPathComponent.hasPrefix(processName + "-") }
            .compactMap { url -> (URL, Date)? in
                let date = (try? url.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
                return date >= cutoff ? (url, date) : nil
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
        return mine.compactMap { (try? String(contentsOf: $0.0, encoding: .utf8)).flatMap(record(fromIPS:)) }
    }
    #endif

    /// Stored MetricKit records and (on macOS) local crash reports, newest first, without duplicates.
    public static func allRecords(dir: URL = defaultDirectory) -> [CrashDiagnosticRecord] {
        var all = load(from: dir)
        #if os(macOS)
        all += localCrashReports()
        #endif
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }.sorted { $0.timestamp > $1.timestamp }
    }

    // MARK: Report

    /// Plain text for "Copy report". Crash details can quote values from the app: the user reads
    /// it before sharing; nothing is sent from here.
    public static func report(_ records: [CrashDiagnosticRecord], appName: String = "Fondation",
                              version: String = appVersion, build: String = appBuild) -> String {
        let header = "\(appName) \(version) (\(build))"
        if records.isEmpty { return "\(header)\nNo crashes recorded." }
        let blocks = records.map { r in
            var lines = ["--- \(r.timestamp.ISO8601Format()) · \(r.appVersion) (\(r.build)) · \(r.source) ---", r.reason]
            lines += r.frames.map { "  \($0)" }
            lines.append(r.detail)
            return lines.joined(separator: "\n")
        }
        return ([header] + blocks).joined(separator: "\n\n")
    }

    // MARK: Helpers

    public static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    public static var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
    }

    static func signalName(_ n: Int) -> String {
        switch n {
        case 4: "SIGILL"
        case 5: "SIGTRAP"
        case 6: "SIGABRT"
        case 8: "SIGFPE"
        case 9: "SIGKILL"
        case 10: "SIGBUS"
        case 11: "SIGSEGV"
        default: "Signal \(n)"
        }
    }

    /// FNV-1a 64: the same id for the same diagnostic in every process (Hasher is seeded per run).
    static func stableID(_ text: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in text.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return String(h, radix: 16)
    }

    private static func parseIPSDate(_ s: String) -> Date? {
        // "2026-12-15 11:44:43.00 -0800"
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}

#if canImport(MetricKit)
/// Subscribes to MetricKit and stores what it delivers: crashes (CrashDiagnosticsLog), hangs,
/// CPU and disk-write exceptions and daily metrics (DiagnosticEventsLog), all redacted. Then
/// uploads them when the user opted in (DiagnosticsSharing). Start it once at launch: MetricKit
/// delivers past diagnostics on the next launch.
public final class CrashDiagnosticsCollector: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    public static let shared = CrashDiagnosticsCollector()
    private let lock = NSLock()
    private var started = false

    public func start() {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        MXMetricManager.shared.add(self)
        store(MXMetricManager.shared.pastDiagnosticPayloads)
        storeMetrics(MXMetricManager.shared.pastPayloads)
        DiagnosticsSharing.uploadSoon()
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        store(payloads)
        DiagnosticsSharing.uploadSoon()
    }

    public func didReceive(_ payloads: [MXMetricPayload]) {
        storeMetrics(payloads)
        DiagnosticsSharing.uploadSoon()
    }

    private func store(_ payloads: [MXDiagnosticPayload]) {
        // Converted here (payloads are not Sendable), written off the calling thread.
        var records: [CrashDiagnosticRecord] = []
        var events: [DiagnosticEventRecord] = []
        for p in payloads {
            let at = p.timeStampEnd
            for c in p.crashDiagnostics ?? [] {
                if let r = CrashDiagnosticsLog.record(fromDiagnosticJSON: c.jsonRepresentation(), timestamp: at) {
                    records.append(r.redacted())
                }
            }
            for h in p.hangDiagnostics ?? [] {
                if let r = DiagnosticEventsLog.record(kind: .hang, json: h.jsonRepresentation(), timestamp: at) { events.append(r) }
            }
            for c in p.cpuExceptionDiagnostics ?? [] {
                if let r = DiagnosticEventsLog.record(kind: .cpuException, json: c.jsonRepresentation(), timestamp: at) { events.append(r) }
            }
            for d in p.diskWriteExceptionDiagnostics ?? [] {
                if let r = DiagnosticEventsLog.record(kind: .diskWriteException, json: d.jsonRepresentation(), timestamp: at) { events.append(r) }
            }
        }
        save(records, events)
    }

    private func storeMetrics(_ payloads: [MXMetricPayload]) {
        let events = payloads.compactMap {
            DiagnosticEventsLog.record(kind: .dailyMetrics, json: $0.jsonRepresentation(), timestamp: $0.timeStampEnd)
        }
        save([], events)
    }

    private func save(_ records: [CrashDiagnosticRecord], _ events: [DiagnosticEventRecord]) {
        guard !records.isEmpty || !events.isEmpty else { return }
        CrashDiagnosticsLog.queue.async {
            if CrashDiagnosticsLog.save(records) > 0 {
                DispatchQueue.main.async { NotificationCenter.default.post(name: CrashDiagnosticsLog.changed, object: nil) }
            }
            if DiagnosticEventsLog.save(events) > 0 {
                DispatchQueue.main.async { NotificationCenter.default.post(name: DiagnosticEventsLog.changed, object: nil) }
            }
        }
    }
}
#endif
