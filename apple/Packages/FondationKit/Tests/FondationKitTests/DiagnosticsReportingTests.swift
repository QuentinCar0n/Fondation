import Foundation
import Testing
@testable import FondationKit

@Suite struct DiagnosticsRedactionTests {
    @Test func homePathsUserNamesAndEmailsAreHidden() {
        let s = DiagnosticsRedaction.redact(
            "open /Users/alice/Projects/x.swift for alice (alice@example.com), other /Users/bob/y",
            homeDirectory: "/Users/alice", userName: "alice")
        #expect(!s.contains("alice"))
        #expect(!s.contains("bob"))
        #expect(s.contains("~/Projects/x.swift"))
        #expect(s.contains("<email>"))
        #expect(s.contains("<user>"))
    }

    @Test func ipAddressesAreHiddenLoopbackKept() {
        let s = DiagnosticsRedaction.redact(
            "mac 192.168.1.42:4319 relay 2001:db8::8a2e:370:7334 link fe80::1%en0 full 2001:0db8:0000:0000:0000:ff00:0042:8329 local 127.0.0.1:4319 ::1 at 12:30:45 v1.2.3",
            homeDirectory: "/nowhere", userName: "x")
        #expect(!s.contains("192.168"))
        #expect(!s.contains("2001:"))
        #expect(!s.contains("fe80"))
        #expect(s.contains("mac <ip>:4319"))
        #expect(s.contains("127.0.0.1:4319"))
        #expect(s.contains(" ::1 "))
        #expect(s.contains("12:30:45"))
        #expect(s.contains("v1.2.3"))
    }

    @Test func iOSContainersAreHidden() {
        let s = DiagnosticsRedaction.redact(
            "/private/var/mobile/Containers/Data/Application/0A1B2C3D-0A1B-0A1B-0A1B-0A1B2C3D4E5F/Library/Caches/x",
            homeDirectory: "/nowhere", userName: "mobile")
        #expect(s == "<container>/Library/Caches/x")
    }

    @Test func secretsAreScrubbedLikeTheDaemon() {
        let s = DiagnosticsRedaction.scrubSecrets(
            "sign-in failed: Bearer abc.def code=XYZ123 client_secret=shh token: t0k user=bob")
        #expect(!s.contains("abc.def") && !s.contains("XYZ123") && !s.contains("shh") && !s.contains("t0k"))
        #expect(s.contains("user=bob"))
        #expect(s.contains("code=[redacted]"))
        #expect(DiagnosticsRedaction.scrubSecrets("callback http://127.0.0.1:33418/callback?code=abc&state=def")
            .contains("code=[redacted]&state=[redacted]"))
        #expect(DiagnosticsRedaction.scrubSecrets("opaque eyJhbGciOiJIUzI1NiJ9xxxxxxxxxxxx1234567890abc done")
            == "opaque [redacted] done")
    }
}

@Suite struct DiagnosticEventsTests {
    static let hangJSON = """
    {"callStackTree":{"callStackPerThread":false,"callStacks":[{"threadAttributed":true,"callStackRootFrames":[
      {"binaryName":"FondationMac","offsetIntoBinaryTextSegment":16,"address":1}]}]},
     "diagnosticMetaData":{"appVersion":"1.2.0","appBuildVersion":"42","hangDuration":"3.2 sec",
       "exceptionReason":{"composedMessage":"user said hello","arguments":["hello"],"formatString":"%@"},
       "path":"/Users/alice/secret.txt"}}
    """

    @Test func hangBecomesASanitizedRecord() throws {
        let r = try #require(DiagnosticEventsLog.record(kind: .hang, json: Data(Self.hangJSON.utf8), timestamp: Date(timeIntervalSince1970: 100)))
        #expect(r.summary == "Hang 3.2 sec")
        #expect(r.appVersion == "1.2.0" && r.build == "42")
        #expect(r.frames == ["FondationMac +0x10"])
        #expect(!r.detail.contains("user said hello"))
        #expect(!r.detail.contains("\"arguments\""))
        #expect(r.detail.contains("formatString"))
        #expect(!r.detail.contains("alice"))
    }

    @Test func metricsAndExceptionsGetSummaries() throws {
        let cpu = #"{"diagnosticMetaData":{"totalCPUTime":"90 sec","totalSampledTime":"180 sec"}}"#
        let disk = #"{"diagnosticMetaData":{"writesCaused":"1.2 GB"}}"#
        let daily = #"{"memoryMetrics":{"peakMemoryUsage":"300 MB"},"appVersion":"2.0"}"#
        let at = Date(timeIntervalSince1970: 0)
        #expect(DiagnosticEventsLog.record(kind: .cpuException, json: Data(cpu.utf8), timestamp: at)?.summary == "CPU exception 90 sec in 180 sec")
        #expect(DiagnosticEventsLog.record(kind: .diskWriteException, json: Data(disk.utf8), timestamp: at)?.summary == "Disk write exception 1.2 GB")
        let m = try #require(DiagnosticEventsLog.record(kind: .dailyMetrics, json: Data(daily.utf8), timestamp: at))
        #expect(m.summary == "Daily metrics, peak memory 300 MB")
        #expect(m.appVersion == "2.0")
        #expect(DiagnosticEventsLog.record(kind: .hang, json: Data("nope".utf8), timestamp: at) == nil)
    }

    @Test func storeIsBoundedAndDeduplicated() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("events-\(UUID().uuidString)")
        defer { DiagnosticEventsLog.clear(dir) }
        func rec(_ i: Int) -> DiagnosticEventRecord {
            DiagnosticEventRecord(id: "e\(i)", kind: .hang, timestamp: Date(timeIntervalSince1970: Double(i)),
                                  appVersion: "1", build: "1", summary: "Hang", frames: [], detail: "{}")
        }
        #expect(DiagnosticEventsLog.save([rec(1), rec(2)], to: dir) == 2)
        #expect(DiagnosticEventsLog.save([rec(2)], to: dir) == 0)
        DiagnosticEventsLog.save((3...(DiagnosticEventsLog.maxRecords + 10)).map(rec), to: dir)
        let all = DiagnosticEventsLog.load(from: dir)
        #expect(all.count == DiagnosticEventsLog.maxRecords)
        #expect(all.first?.id == "e\(DiagnosticEventsLog.maxRecords + 10)")
    }

    @Test func crashRecordsAreRedactedForExport() {
        let r = CrashDiagnosticRecord(id: "c", timestamp: .now, appVersion: "1", build: "1",
                                      reason: "crash in /Users/alice/x", frames: ["/Users/alice/lib +0x1"],
                                      detail: "{\"procPath\":\"/Users/alice/App\"}", source: "ips")
        let red = r.redacted()
        #expect(!red.reason.contains("alice") && !red.frames[0].contains("alice") && !red.detail.contains("alice"))
    }
}

@Suite struct DiagnosticsSharingTests {
    actor Recorder: DiagnosticsUploader {
        var bodies: [Data] = []
        var fail = false
        func setFail(_ v: Bool) { fail = v }
        nonisolated func upload(_ body: Data) async throws { try await record(body) }
        private func record(_ body: Data) throws {
            if fail { throw URLError(.notConnectedToInternet) }
            bodies.append(body)
        }
    }

    @Test func onlyHTTPSOrLoopbackURLsAreAccepted() {
        #expect(DiagnosticsSharing.validURL("https://diag.example.com/v1/reports") != nil)
        #expect(DiagnosticsSharing.validURL("http://127.0.0.1:8080/r") != nil)
        #expect(DiagnosticsSharing.validURL("http://diag.example.com/r") == nil)
        #expect(DiagnosticsSharing.validURL("") == nil)
        #expect(DiagnosticsSharing.validURL(nil) == nil)
        #expect(DiagnosticsSharing.validURL("file:///etc/passwd") == nil)
    }

    @Test func pendingReportsAreSentOnceInBatches() async throws {
        let sent = FileManager.default.temporaryDirectory.appendingPathComponent("sent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: sent) }
        let crashes = (0..<30).map {
            CrashDiagnosticRecord(id: "c\($0)", timestamp: Date(timeIntervalSince1970: Double($0)), appVersion: "1",
                                  build: "1", reason: "SIGSEGV at /Users/alice/x", frames: [], detail: "{}", source: "metrickit")
        }
        let events = [DiagnosticEventRecord(id: "e1", kind: .hang, timestamp: .now, appVersion: "1", build: "1",
                                            summary: "Hang", frames: [], detail: "{}")]
        let up = Recorder()
        let n = await DiagnosticsSharing.uploadPending(using: up, crashes: crashes, events: events, sentFile: sent)
        #expect(n == 31)
        let bodies = await up.bodies
        #expect(bodies.count == 2)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let first = try dec.decode(DiagnosticsUploadPayload.self, from: bodies[0])
        #expect(first.schema == 1 && first.reports.count == DiagnosticsSharing.batchSize)
        #expect(!String(decoding: bodies[0], as: UTF8.self).contains("alice"))
        // Already sent: nothing goes out again.
        #expect(await DiagnosticsSharing.uploadPending(using: up, crashes: crashes, events: events, sentFile: sent) == 0)
    }

    @Test func aFailureStopsAndKeepsReportsPending() async {
        let sent = FileManager.default.temporaryDirectory.appendingPathComponent("sent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: sent) }
        let events = [DiagnosticEventRecord(id: "e1", kind: .hang, timestamp: .now, appVersion: "1", build: "1",
                                            summary: "Hang", frames: [], detail: "{}")]
        let up = Recorder()
        await up.setFail(true)
        #expect(await DiagnosticsSharing.uploadPending(using: up, crashes: [], events: events, sentFile: sent) == 0)
        await up.setFail(false)
        #expect(await DiagnosticsSharing.uploadPending(using: up, crashes: [], events: events, sentFile: sent) == 1)
    }

    struct Refusing: DiagnosticsUploader {
        let code: Int
        func upload(_ body: Data) async throws { throw HTTPDiagnosticsUploader.UploadError.status(code) }
    }

    @Test func aPermanentRefusalDropsTheBatchButRateLimitOr404KeepsIt() async {
        let sent = FileManager.default.temporaryDirectory.appendingPathComponent("sent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: sent) }
        let events = [DiagnosticEventRecord(id: "e1", kind: .hang, timestamp: .now, appVersion: "1", build: "1",
                                            summary: "Hang", frames: [], detail: "{}")]
        #expect(await DiagnosticsSharing.uploadPending(using: Refusing(code: 429), crashes: [], events: events, sentFile: sent) == 0)
        #expect(await DiagnosticsSharing.uploadPending(using: Refusing(code: 404), crashes: [], events: events, sentFile: sent) == 0)
        #expect(!DiagnosticsSharing.loadSent(sent).contains("e1"))
        #expect(await DiagnosticsSharing.uploadPending(using: Refusing(code: 413), crashes: [], events: events, sentFile: sent) == 0)
        #expect(DiagnosticsSharing.loadSent(sent).contains("e1"))
    }

    @Test func reportsStayWithinTheServerLimits() {
        let huge = String(repeating: "é", count: 100_000)
        let r = CrashDiagnosticRecord(id: "c", timestamp: .now, appVersion: "1", build: "1", reason: huge,
                                      frames: Array(repeating: huge, count: 50), detail: huge, source: "ips")
        let rep = DiagnosticsUploadPayload.Report(crash: r)
        #expect(rep.detail.utf8.count <= DiagnosticsUploadPayload.Report.maxDetailBytes)
        #expect(rep.summary.utf8.count <= DiagnosticsUploadPayload.Report.maxSummaryBytes)
        #expect(rep.frames.count == DiagnosticsUploadPayload.Report.maxFrames)
        #expect(rep.frames.allSatisfy { $0.utf8.count <= DiagnosticsUploadPayload.Report.maxFrameBytes })
        #expect(rep.detail.hasSuffix("...[cut]"))
        #expect(DiagnosticsUploadPayload.Report.cut("short", to: 64) == "short")
    }
}

@Suite struct DiagnosticsExportTests {
    @Test func folderHoldsRedactedReportsAndLogs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let crash = CrashDiagnosticRecord(id: "c/1", timestamp: .now, appVersion: "1", build: "1",
                                          reason: "SIGABRT /Users/alice/x", frames: [], detail: "{}", source: "ips")
        let log = [FondationLog.Entry(date: .now, category: .network, level: .error, operation: "GET /api/x", detail: "HTTP 500")]
        try DiagnosticsExport.writeFolder(at: dir, crashes: [crash], events: [], clientLog: log,
                                          attachments: [.init(name: "../daemon.json", text: "token=abc /Users/alice/y")])
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path))
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("README.txt").path))
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("crashes/c_1.json").path))
        let daemon = try String(contentsOf: dir.appendingPathComponent("logs/_daemon.json"), encoding: .utf8)
        #expect(!daemon.contains("abc") && !daemon.contains("alice"))
        let crashText = try String(contentsOf: dir.appendingPathComponent("crashes/c_1.json"), encoding: .utf8)
        #expect(!crashText.contains("alice"))
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("manifest.json"))) as? [String: Any]
        #expect(manifest?["crashCount"] as? Int == 1)
        #expect(manifest?["clientLogCount"] as? Int == 1)
    }

    @Test func zipIsWritten() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let folder = work.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folder.appendingPathComponent("a.txt"))
        let zip = work.appendingPathComponent("bundle.zip")
        try DiagnosticsExport.zipFolder(folder, to: zip)
        let head = try Data(contentsOf: zip).prefix(2)
        #expect(head == Data("PK".utf8))
    }

    @Test func tailStartsAtALine() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: f) }
        try Data((0..<100).map { "line \($0)\n" }.joined().utf8).write(to: f)
        let t = try #require(DiagnosticsExport.tail(of: f, maxBytes: 40))
        #expect(t.hasPrefix("line "))
        #expect(t.hasSuffix("line 99\n"))
        #expect(DiagnosticsExport.tail(of: f.appendingPathExtension("none")) == nil)
    }
}

@Suite struct FondationLogTests {
    @Test func failuresLandInTheRingWithoutDetails() {
        struct Boom: Error {}
        FondationLog.failure(.persistence, "cache.write.test", CocoaError(.fileWriteNoPermission))
        FondationLog.failure(.network, "cancelled.test", CancellationError())
        let r: Int? = FondationLog.attempt(.sync, "attempt.test") { throw Boom() }
        #expect(r == nil)
        let recent = FondationLog.recent
        #expect(recent.contains { $0.operation == "cache.write.test" && $0.detail == "NSCocoaErrorDomain 513" })
        #expect(!recent.contains { $0.operation == "cancelled.test" })
        #expect(recent.contains { $0.operation == "attempt.test" && $0.category == .sync })
    }

    @Test func errorKindsAreGeneric() {
        #expect(FondationLog.errorKind(URLError(.cannotConnectToHost)) == "NSURLErrorDomain -1004")
        #expect(FondationLog.errorKind(DaemonRequestError.status(503, "x")) == "DaemonRequestError.status 503")
        #expect(FondationLog.isCancellation(URLError(.cancelled)))
    }

    @Test func logPathMasksIds() {
        let u = URL(string: "http://127.0.0.1:4000/api/threads/3f2a9c1e-77aa-4b1e-9d1f-2b7c1a0e9f11/messages?q=secret")
        #expect(DaemonClient.logPath(u) == "/api/threads/:id/messages")
        #expect(DaemonClient.logPath(URL(string: "http://h/api/kv/diagnostics.crash-reports")) == "/api/kv/diagnostics.crash-reports")
        #expect(DaemonClient.logPath(URL(string: "http://h/api/files/123")) == "/api/files/:id")
    }
}
