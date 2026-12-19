import Foundation

/// "Export diagnostics" (OPS2): one zip the user reads and shares (share sheet) when they report
/// a problem. Everything in it is redacted (`DiagnosticsRedaction`):
///
/// - `manifest.json`: app, build, OS, platform, date, the sharing switch, record counts;
/// - `crashes/<id>.json`: crash records (MetricKit, and `.ips` reports on macOS);
/// - `events/<id>.json`: hangs, CPU and disk-write exceptions, daily metrics;
/// - `client-log.json`: the recent failures logged through `FondationLog` (operation and error
///   kind only);
/// - `logs/...`: the account relay tunnel's log tail, and what the caller attaches (the daemon's
///   panics and log tails from `GET /api/diagnostics/export`, or on the Mac the local
///   `fondationd.log` tail);
/// - `README.txt`: what the zip holds and what it never holds.
public enum DiagnosticsExport {
    /// A text file added under `logs/`, redacted before it is written.
    public struct Attachment: Sendable, Equatable {
        public let name: String
        public let text: String
        public init(name: String, text: String) {
            self.name = name
            self.text = text
        }
    }

    public struct Manifest: Codable, Sendable, Equatable {
        public let generatedAt: Date
        public let platform: String
        public let osVersion: String
        public let appVersion: String
        public let build: String
        public let shareCrashReports: Bool
        public let uploadConfigured: Bool
        public let crashCount: Int
        public let eventCount: Int
        public let clientLogCount: Int
        public let attachments: [String]
    }

    /// Default tail of a log file.
    public static let tailBytes = 256 * 1024

    /// Writes the export folder. Pure: every input is a parameter, for tests.
    public static func writeFolder(at dir: URL, crashes: [CrashDiagnosticRecord],
                                   events: [DiagnosticEventRecord], clientLog: [FondationLog.Entry],
                                   attachments: [Attachment], now: Date = Date()) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = DiagnosticsUploadPayload.current(reports: [])
        let manifest = Manifest(
            generatedAt: now, platform: payload.platform, osVersion: payload.osVersion,
            appVersion: payload.appVersion, build: payload.build,
            shareCrashReports: DiagnosticsSharing.isOptedIn,
            uploadConfigured: DiagnosticsSharing.uploadURL != nil,
            crashCount: crashes.count, eventCount: events.count, clientLogCount: clientLog.count,
            attachments: attachments.map { safeName($0.name) })
        try enc.encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))
        if !crashes.isEmpty {
            let sub = dir.appendingPathComponent("crashes", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for c in crashes {
                try enc.encode(c.redacted()).write(to: sub.appendingPathComponent("\(safeName(c.id)).json"))
            }
        }
        if !events.isEmpty {
            let sub = dir.appendingPathComponent("events", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for e in events {
                try enc.encode(e).write(to: sub.appendingPathComponent("\(safeName(e.id)).json"))
            }
        }
        try enc.encode(clientLog).write(to: dir.appendingPathComponent("client-log.json"))
        if !attachments.isEmpty {
            let sub = dir.appendingPathComponent("logs", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for a in attachments {
                try Data(DiagnosticsRedaction.redact(a.text).utf8).write(to: sub.appendingPathComponent(safeName(a.name)))
            }
        }
        try Data(readme.utf8).write(to: dir.appendingPathComponent("README.txt"))
    }

    /// Builds the zip in a fresh temporary folder and returns its URL
    /// (`Fondation-diagnostics-<date>.zip`). The caller shares it; the system clears temp files.
    public static func makeZip(attachments: [Attachment] = [], now: Date = Date()) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let stamp = now.ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: false))
                .replacingOccurrences(of: ":", with: "-")
            let name = "Fondation-diagnostics-\(stamp)"
            let work = FileManager.default.temporaryDirectory
                .appendingPathComponent("fondation-diagnostics-\(UUID().uuidString)", isDirectory: true)
            let folder = work.appendingPathComponent(name, isDirectory: true)
            var all = attachments
            if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
               let relay = tail(of: caches.appendingPathComponent("relay-tunnel.log")) {
                all.append(Attachment(name: "relay-tunnel.log", text: relay))
            }
            try writeFolder(at: folder, crashes: CrashDiagnosticsLog.allRecords(),
                            events: DiagnosticEventsLog.load(), clientLog: FondationLog.recent,
                            attachments: all, now: now)
            let zip = work.appendingPathComponent("\(name).zip")
            try zipFolder(folder, to: zip)
            try? FileManager.default.removeItem(at: folder)
            return zip
        }.value
    }

    /// Zips `folder` with the system's own archiver (`NSFileCoordinator` `.forUploading`, on iOS
    /// and macOS alike): no third-party zip code.
    public static func zipFolder(_ folder: URL, to dest: URL) throws {
        var coordError: NSError?
        var copyError: (any Error)?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordError) { zipped in
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: zipped, to: dest)
            } catch {
                copyError = error
            }
        }
        if let e = coordError ?? copyError {
            FondationLog.failure(.diagnostics, "export.zip", e)
            throw e
        }
    }

    // MARK: Daemon side

    /// The daemon's redacted panics and log tail (`GET /api/diagnostics/export`), nil when the
    /// daemon does not answer (an older daemon, or none running).
    public static func daemonAttachment(baseURL: URL) async -> Attachment? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/diagnostics/export"))
        req.timeoutInterval = 10
        guard let (data, resp) = await FondationLog.attempt(.diagnostics, "export.daemon", {
            try await DaemonClient.shared.data(for: req)
        }) else { return nil }
        guard DaemonClient.status(resp) == 200 else {
            FondationLog.problem(.diagnostics, "export.daemon", "HTTP \(DaemonClient.status(resp))")
            return nil
        }
        return Attachment(name: "daemon-diagnostics.json", text: String(decoding: data, as: UTF8.self))
    }

    /// The last `maxBytes` of a text file, from the start of a line. Nil when it cannot be read.
    public static func tail(of file: URL, maxBytes: Int = tailBytes) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        do {
            try h.seek(toOffset: start)
            let data = try h.readToEnd() ?? Data()
            var text = String(decoding: data, as: UTF8.self)
            if start > 0, let nl = text.firstIndex(of: "\n") { text = String(text[text.index(after: nl)...]) }
            return text
        } catch {
            FondationLog.failure(.diagnostics, "export.tail", error)
            return nil
        }
    }

    /// A file name without path separators or leading dots.
    static func safeName(_ s: String) -> String {
        let cleaned = s.map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "_" }
        let name = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name.isEmpty ? "file" : name
    }

    static let readme = """
    Fondation diagnostics export

    This zip holds the crash, hang and performance reports of this device, the recent failures \
    the app logged (operation and error kind only), the end of the relay connection log, and \
    when available the Fondation server's panic reports and the end of its logs.

    It never holds your messages, threads, files or credentials. Paths under your home folder \
    are shown as ~, your user name and e-mail addresses are replaced, and anything that looks \
    like a token is removed. Read it before you share it.
    """
}
