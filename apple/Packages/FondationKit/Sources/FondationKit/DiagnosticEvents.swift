import Foundation

/// A non-crash diagnostic of this app (OPS2): a hang, a CPU or disk-write exception, or one day
/// of MetricKit metrics. Crashes stay in `CrashDiagnosticsLog`. Stored redacted
/// (`DiagnosticsRedaction`), bounded, on this device; uploaded only when the user turned on
/// "Share crash reports" and the build has an upload URL (`DiagnosticsSharing`).
public struct DiagnosticEventRecord: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case hang
        case cpuException
        case diskWriteException
        case dailyMetrics
    }

    public let id: String
    public let kind: Kind
    public let timestamp: Date
    public let appVersion: String
    public let build: String
    /// "Hang 3.2 sec", "CPU 90 sec in 180 sec", "Disk writes 1.2 GB", "Daily metrics".
    public let summary: String
    /// Top of the attributed thread, innermost first (empty for metrics).
    public let frames: [String]
    /// The redacted MetricKit JSON, cut to `DiagnosticEventsLog.maxDetailBytes`.
    public let detail: String

    public init(id: String, kind: Kind, timestamp: Date, appVersion: String, build: String,
                summary: String, frames: [String], detail: String) {
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
        self.appVersion = appVersion
        self.build = build
        self.summary = summary
        self.frames = frames
        self.detail = detail
    }
}

public enum DiagnosticEventsLog {
    public static let maxRecords = 100
    /// A daily metrics payload is 10 to 40 KB: keep the store small.
    public static let maxDetailBytes = 64 * 1024
    public static let changed = Notification.Name("fondation.diagnosticEvents.changed")

    /// `Application Support/<bundle id>/Diagnostics/events`, next to the crash records.
    public static var defaultDirectory: URL {
        CrashDiagnosticsLog.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("events", isDirectory: true)
    }

    /// Stored records, newest first.
    public static func load(from dir: URL = defaultDirectory) -> [DiagnosticEventRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(DiagnosticEventRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.timestamp > $1.timestamp }
    }

    /// Writes the records not stored yet, keeps the newest `maxRecords`. Returns how many were new.
    @discardableResult
    public static func save(_ records: [DiagnosticEventRecord], to dir: URL = defaultDirectory) -> Int {
        guard !records.isEmpty else { return 0 }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            FondationLog.failure(.diagnostics, "events.create_dir", error)
            return 0
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var added = 0
        for r in records {
            let url = dir.appendingPathComponent("\(r.id).json")
            guard !fm.fileExists(atPath: url.path) else { continue }
            do {
                try encoder.encode(r).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                added += 1
            } catch {
                FondationLog.failure(.diagnostics, "events.write", error)
            }
        }
        for old in load(from: dir).dropFirst(maxRecords) {
            try? fm.removeItem(at: dir.appendingPathComponent("\(old.id).json"))
        }
        return added
    }

    public static func clear(_ dir: URL = defaultDirectory) {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: MetricKit JSON

    /// A record from the `jsonRepresentation()` of a hang, CPU or disk-write diagnostic, or of a
    /// metric payload. The JSON is sanitized and redacted before it is kept.
    public static func record(kind: DiagnosticEventRecord.Kind, json: Data, timestamp: Date,
                              fallbackVersion: String = CrashDiagnosticsLog.appVersion,
                              fallbackBuild: String = CrashDiagnosticsLog.appBuild) -> DiagnosticEventRecord? {
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        let meta = obj["diagnosticMetaData"] as? [String: Any] ?? obj["metaData"] as? [String: Any] ?? [:]
        let summary: String
        switch kind {
        case .hang:
            summary = "Hang" + ((meta["hangDuration"] as? String).map { " \($0)" } ?? "")
        case .cpuException:
            let cpu = meta["totalCPUTime"] as? String
            let sampled = meta["totalSampledTime"] as? String
            summary = "CPU exception" + (cpu.map { " \($0)" } ?? "") + (sampled.map { " in \($0)" } ?? "")
        case .diskWriteException:
            summary = "Disk write exception" + ((meta["writesCaused"] as? String).map { " \($0)" } ?? "")
        case .dailyMetrics:
            let memory = ((obj["memoryMetrics"] as? [String: Any])?["peakMemoryUsage"] as? String).map { ", peak memory \($0)" } ?? ""
            summary = "Daily metrics" + memory
        }
        var detail = sanitizedJSONText(json)
        if detail.utf8.count > maxDetailBytes {
            detail = String(decoding: Data(detail.utf8).prefix(maxDetailBytes), as: UTF8.self) + "…[cut]"
        }
        let version = meta["appVersion"] as? String ?? obj["appVersion"] as? String ?? fallbackVersion
        let build = meta["appBuildVersion"] as? String ?? fallbackBuild
        return DiagnosticEventRecord(
            id: CrashDiagnosticsLog.stableID("\(kind.rawValue)|\(Int(timestamp.timeIntervalSince1970))|\(detail)"),
            kind: kind, timestamp: timestamp, appVersion: version, build: build, summary: summary,
            frames: kind == .dailyMetrics ? [] : CrashDiagnosticsLog.topFrames(callStackTree: obj["callStackTree"]),
            detail: detail)
    }

    /// MetricKit JSON without the fields that can quote app data (an Objective-C exception's
    /// composed message and its arguments), then redacted. Falls back to redacting the text.
    public static func sanitizedJSONText(_ json: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: json),
              let clean = try? JSONSerialization.data(withJSONObject: strip(obj), options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return DiagnosticsRedaction.redact(String(decoding: json, as: UTF8.self))
        }
        return DiagnosticsRedaction.redact(String(decoding: clean, as: UTF8.self))
    }

    static let droppedKeys: Set<String> = ["composedMessage", "arguments"]

    static func strip(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict where !droppedKeys.contains(k) { out[k] = strip(v) }
            return out
        }
        if let array = value as? [Any] { return array.map(strip) }
        return value
    }
}

public extension CrashDiagnosticRecord {
    /// The same record with its reason, frames and detail sanitized and redacted, for the store,
    /// an export or an upload.
    func redacted() -> CrashDiagnosticRecord {
        let cleanDetail = source == "metrickit"
            ? DiagnosticEventsLog.sanitizedJSONText(Data(detail.utf8))
            : DiagnosticsRedaction.redact(detail)
        return CrashDiagnosticRecord(
            id: id, timestamp: timestamp, appVersion: appVersion, build: build,
            reason: DiagnosticsRedaction.redact(reason),
            frames: frames.map { DiagnosticsRedaction.redact($0) },
            detail: cleanDetail, source: source)
    }
}
