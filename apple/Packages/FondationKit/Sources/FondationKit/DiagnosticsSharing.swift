import Foundation

/// "Share crash reports" (OPS2): opt-in, off by default, upload of the redacted crash and
/// diagnostic records of this device to the endpoint the build names.
///
/// - The switch: `UserDefaults` key `diagnostics.shareCrashReports`, false unless the user turns
///   it on in Settings > Diagnostics.
/// - The endpoint: Info.plist key `FondationDiagnosticsUploadURL`, or the environment variable
///   `FONDATION_DIAGNOSTICS_UPLOAD_URL` (development). Unset or invalid: nothing is ever sent and
///   the switch says so. See docs/release/crash-reports.md for the payload and the server side.
/// - What is sent: `DiagnosticsUploadPayload`: app and OS versions, then each record's kind,
///   time, reason or summary, top frames and sanitized MetricKit JSON, all passed through
///   `DiagnosticsRedaction`. No device id, no account, no thread content, no path under home.
public enum DiagnosticsSharing {
    public static let optInKey = "diagnostics.shareCrashReports"
    public static let infoPlistURLKey = "FondationDiagnosticsUploadURL"
    public static let environmentURLKey = "FONDATION_DIAGNOSTICS_UPLOAD_URL"
    /// Records per request.
    public static let batchSize = 25

    public static var isOptedIn: Bool {
        get { UserDefaults.standard.bool(forKey: optInKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: optInKey)
            if newValue { uploadSoon() }
        }
    }

    /// The configured endpoint, nil when sharing is not available in this build.
    public static var uploadURL: URL? {
        let env = ProcessInfo.processInfo.environment[environmentURLKey]
        let plist = Bundle.main.object(forInfoDictionaryKey: infoPlistURLKey) as? String
        return validURL(env) ?? validURL(plist)
    }

    /// HTTPS, or HTTP on loopback (a local test server). Anything else is ignored.
    public static func validURL(_ text: String?) -> URL? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
              let url = URL(string: t), let host = url.host, !host.isEmpty else { return nil }
        switch url.scheme?.lowercased() {
        case "https": return url
        case "http": return ["127.0.0.1", "localhost", "::1"].contains(host) ? url : nil
        default: return nil
        }
    }

    // MARK: Upload

    private static let pending = PendingFlag()

    /// Uploads the records not sent yet, a few seconds from now, at most one run at a time. Does
    /// nothing when the user has not opted in or no endpoint is configured.
    public static func uploadSoon() {
        guard isOptedIn, let url = uploadURL, pending.claim() else { return }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(5))
            await uploadPending(using: HTTPDiagnosticsUploader(url: url))
            pending.release()
        }
    }

    /// Sends every unsent record in batches. Returns how many were sent. Stops at the first
    /// failure (logged under `diagnostics`); the next launch retries.
    @discardableResult
    public static func uploadPending(using uploader: any DiagnosticsUploader,
                                     crashes: [CrashDiagnosticRecord]? = nil,
                                     events: [DiagnosticEventRecord]? = nil,
                                     sentFile: URL = defaultSentFile) async -> Int {
        let crashList = (crashes ?? CrashDiagnosticsLog.allRecords()).map { $0.redacted() }
        let eventList = events ?? DiagnosticEventsLog.load()
        var sent = loadSent(sentFile)
        let reports = (crashList.map(DiagnosticsUploadPayload.Report.init(crash:))
            + eventList.map(DiagnosticsUploadPayload.Report.init(event:)))
            .filter { !sent.contains($0.id) }
        var count = 0
        for start in stride(from: 0, to: reports.count, by: batchSize) {
            let batch = Array(reports[start..<min(start + batchSize, reports.count)])
            do {
                try await uploader.upload(try DiagnosticsUploadPayload.current(reports: batch).encoded())
            } catch let HTTPDiagnosticsUploader.UploadError.status(code) where isPermanentRejection(code) {
                // The server refused this batch for good (bad format, too large): sending it
                // again cannot succeed, so it is dropped instead of blocking every later batch.
                FondationLog.failure(.diagnostics, "crash_reports.rejected", HTTPDiagnosticsUploader.UploadError.status(code))
                sent.formUnion(batch.map(\.id))
                saveSent(sent, to: sentFile)
                continue
            } catch {
                FondationLog.failure(.diagnostics, "crash_reports.upload", error)
                break
            }
            sent.formUnion(batch.map(\.id))
            count += batch.count
            saveSent(sent, to: sentFile)
        }
        if count > 0 { FondationLog.notice(.diagnostics, "crash_reports.uploaded", "\(count)") }
        return count
    }

    /// 400 (bad format), 413 (too large), 415 (content type) and 422: the account service's
    /// `POST /diagnostics` will refuse the same batch again. Anything else (404 before the
    /// server is deployed, 429, 5xx) is retried at the next launch.
    static func isPermanentRejection(_ code: Int) -> Bool {
        [400, 413, 415, 422].contains(code)
    }

    public static var defaultSentFile: URL {
        CrashDiagnosticsLog.defaultDirectory.deletingLastPathComponent().appendingPathComponent("uploaded.json")
    }

    static func loadSent(_ url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return Set((try? JSONDecoder().decode([String].self, from: data)) ?? [])
    }

    /// At most 1000 ids: both stores hold far fewer records, so a sent record is never resent.
    static func saveSent(_ ids: Set<String>, to url: URL) {
        let kept = Array(ids.sorted().suffix(1000))
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(kept).write(to: url, options: .atomic)
        } catch {
            FondationLog.failure(.persistence, "crash_reports.save_sent", error)
        }
    }

    final class PendingFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var busy = false
        func claim() -> Bool { lock.withLock { if busy { return false }; busy = true; return true } }
        func release() { lock.withLock { busy = false } }
    }
}

/// Sends one encoded `DiagnosticsUploadPayload`. Pluggable: tests provide their own.
public protocol DiagnosticsUploader: Sendable {
    func upload(_ body: Data) async throws
}

/// `POST <url>` with `Content-Type: application/json`. Its own ephemeral session: no cookie, no
/// cache, no daemon credential (an external host, never a Fondation daemon).
public struct HTTPDiagnosticsUploader: DiagnosticsUploader {
    public let url: URL

    public init(url: URL) { self.url = url }

    public enum UploadError: Error, Equatable { case status(Int) }

    public func upload(_ body: Data) async throws {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (_, resp) = try await session.upload(for: req, from: body)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw UploadError.status(code) }
    }
}

/// What "Share crash reports" sends (schema 1, documented in docs/release/crash-reports.md).
public struct DiagnosticsUploadPayload: Codable, Sendable, Equatable {
    public struct Report: Codable, Sendable, Equatable {
        public let id: String
        /// "crash", "hang", "cpuException", "diskWriteException", "dailyMetrics".
        public let kind: String
        public let timestamp: Date
        public let appVersion: String
        public let build: String
        public let summary: String
        public let frames: [String]
        public let detail: String

        /// Bounds the account service enforces per report (`services/account`, diagnostics.go):
        /// the detail is cut to 64 KiB, the summary to 1 KiB, at most 32 frames of 256 bytes.
        public static let maxDetailBytes = 64 * 1024
        public static let maxSummaryBytes = 1024
        public static let maxFrames = 32
        public static let maxFrameBytes = 256

        public init(crash r: CrashDiagnosticRecord) {
            id = r.id
            kind = "crash"
            timestamp = r.timestamp
            appVersion = r.appVersion
            build = r.build
            summary = Self.cut(r.reason, to: Self.maxSummaryBytes)
            frames = r.frames.prefix(Self.maxFrames).map { Self.cut($0, to: Self.maxFrameBytes) }
            detail = Self.cut(r.detail, to: Self.maxDetailBytes)
        }

        public init(event r: DiagnosticEventRecord) {
            id = r.id
            kind = r.kind.rawValue
            timestamp = r.timestamp
            appVersion = r.appVersion
            build = r.build
            summary = Self.cut(r.summary, to: Self.maxSummaryBytes)
            frames = r.frames.prefix(Self.maxFrames).map { Self.cut($0, to: Self.maxFrameBytes) }
            detail = Self.cut(r.detail, to: Self.maxDetailBytes)
        }

        /// At most `limit` UTF-8 bytes, marker included, never splitting a character.
        static func cut(_ text: String, to limit: Int) -> String {
            guard text.utf8.count > limit else { return text }
            let marker = "...[cut]"
            var out = ""
            var used = 0
            for ch in text {
                let n = String(ch).utf8.count
                if used + n > limit - marker.utf8.count { break }
                out.append(ch)
                used += n
            }
            return out + marker
        }
    }

    public var schema = 1
    /// "mac" or "ios".
    public let platform: String
    public let osVersion: String
    public let appVersion: String
    public let build: String
    public let reports: [Report]

    public static func current(reports: [Report]) -> DiagnosticsUploadPayload {
        #if os(macOS)
        let platform = "mac"
        #else
        let platform = "ios"
        #endif
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return DiagnosticsUploadPayload(
            platform: platform, osVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            appVersion: CrashDiagnosticsLog.appVersion, build: CrashDiagnosticsLog.appBuild, reports: reports)
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return try e.encode(self)
    }
}
