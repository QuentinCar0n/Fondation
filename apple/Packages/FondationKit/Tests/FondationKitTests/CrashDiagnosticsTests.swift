import Foundation
import Testing
@testable import FondationKit

@Suite struct CrashDiagnosticsTests {
    /// Shape of `MXCrashDiagnostic.jsonRepresentation()`.
    static let metricKitJSON = """
    {"version":"1.0.0","callStackTree":{"callStackPerThread":true,"callStacks":[
      {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"libsystem_kernel.dylib","offsetIntoBinaryTextSegment":4096,"address":1}]},
      {"threadAttributed":true,"callStackRootFrames":[{"binaryName":"libsystem_kernel.dylib","offsetIntoBinaryTextSegment":38480,"address":2,
        "subFrames":[{"binaryName":"AttributeGraph","offsetIntoBinaryTextSegment":198324,"address":3,
          "subFrames":[{"binaryName":"FondationMac","offsetIntoBinaryTextSegment":255,"address":4}]}]}]}]},
     "diagnosticMetaData":{"appVersion":"0.1.0","appBuildVersion":"10099","signal":6,"exceptionType":10,
       "terminationReason":"Namespace SIGNAL, Code 0x6","platformArchitecture":"arm64"}}
    """

    @Test func metricKitDiagnosticBecomesARecord() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let r = try #require(CrashDiagnosticsLog.record(fromDiagnosticJSON: Data(Self.metricKitJSON.utf8), timestamp: date))
        #expect(r.reason == "SIGABRT, Namespace SIGNAL, Code 0x6")
        #expect(r.appVersion == "0.1.0" && r.build == "10099")
        #expect(r.frames == ["libsystem_kernel.dylib +0x9650", "AttributeGraph +0x306b4", "FondationMac +0xff"])
        #expect(r.source == "metrickit")
        // Same diagnostic, same id, in any process.
        let again = try #require(CrashDiagnosticsLog.record(fromDiagnosticJSON: Data(Self.metricKitJSON.utf8), timestamp: date))
        #expect(again.id == r.id)
    }

    @Test func garbageIsNotARecord() {
        #expect(CrashDiagnosticsLog.record(fromDiagnosticJSON: Data("nope".utf8), timestamp: .now) == nil)
        #expect(CrashDiagnosticsLog.record(fromDiagnosticJSON: Data("{}".utf8), timestamp: .now) == nil)
        #expect(CrashDiagnosticsLog.record(fromIPS: "not a report") == nil)
        #expect(CrashDiagnosticsLog.topFrames(callStackTree: ["callStacks": []]) == [])
    }

    @Test func missingTerminationReasonFallsBackToSignalAndException() throws {
        let json = #"{"diagnosticMetaData":{"signal":11,"exceptionType":1}}"#
        let r = try #require(CrashDiagnosticsLog.record(fromDiagnosticJSON: Data(json.utf8), timestamp: .now))
        #expect(r.reason == "SIGSEGV (exception 1)")
        #expect(r.frames.isEmpty)
    }

    @Test func ipsReportBecomesARecord() throws {
        // Trimmed from the FondationMac crash of 2026-12-15 (state set during a view update).
        let header = #"{"app_name":"FondationMac","timestamp":"2026-12-15 11:44:43.00 -0800","app_version":"0.1.0","bug_type":"309","build_version":"10099","incident_id":"ABC-123"}"#
        let body = """
        {"exception":{"type":"EXC_CRASH","signal":"SIGABRT"},"termination":{"indicator":"Abort trap: 6"},
         "asi":{"libsystem_c.dylib":["abort() called"]},"faultingThread":0,
         "usedImages":[{"name":"AttributeGraph"},{"name":"SwiftUICore"}],
         "threads":[{"frames":[{"imageIndex":0,"symbol":"AG::precondition_failure(char const*, ...)","imageOffset":198324},
                               {"imageIndex":1,"imageOffset":4660},{"imageIndex":9,"imageOffset":1}]}]}
        """
        let r = try #require(CrashDiagnosticsLog.record(fromIPS: header + "\n" + body))
        #expect(r.id == "ABC-123")
        #expect(r.reason == "EXC_CRASH, SIGABRT, Abort trap: 6, abort() called")
        #expect(r.frames == ["AttributeGraph AG::precondition_failure(char const*, ...)", "SwiftUICore +0x1234", "? +0x1"])
        #expect(r.appVersion == "0.1.0" && r.build == "10099")
        #expect(r.timestamp.timeIntervalSince1970 > 1_700_000_000)
    }

    @Test func saveDeduplicatesAndKeepsTheNewest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("crash-diag-\(UUID().uuidString)")
        defer { CrashDiagnosticsLog.clear(dir) }
        func rec(_ i: Int) -> CrashDiagnosticRecord {
            CrashDiagnosticRecord(id: "r\(i)", timestamp: Date(timeIntervalSince1970: TimeInterval(1_000 + i)), appVersion: "1",
                                  build: "1", reason: "SIGSEGV", frames: [], detail: "{}", source: "metrickit")
        }
        #expect(CrashDiagnosticsLog.save([rec(1), rec(2)], to: dir) == 2)
        #expect(CrashDiagnosticsLog.save([rec(2)], to: dir) == 0)
        #expect(CrashDiagnosticsLog.load(from: dir).map(\.id) == ["r2", "r1"])
        let many = (3..<(CrashDiagnosticsLog.maxRecords + 10)).map(rec)
        CrashDiagnosticsLog.save(many, to: dir)
        let kept = CrashDiagnosticsLog.load(from: dir)
        #expect(kept.count == CrashDiagnosticsLog.maxRecords)
        #expect(kept.first?.id == "r\(CrashDiagnosticsLog.maxRecords + 9)")
        // A corrupt file is skipped, never a crash.
        try Data("{".utf8).write(to: dir.appendingPathComponent("broken.json"))
        #expect(CrashDiagnosticsLog.load(from: dir).count == CrashDiagnosticsLog.maxRecords)
    }

    @Test func reportListsEveryCrash() throws {
        let r = try #require(CrashDiagnosticsLog.record(fromDiagnosticJSON: Data(Self.metricKitJSON.utf8), timestamp: .now))
        let text = CrashDiagnosticsLog.report([r], appName: "Fondation", version: "0.1.0", build: "10099")
        #expect(text.hasPrefix("Fondation 0.1.0 (10099)"))
        #expect(text.contains("SIGABRT, Namespace SIGNAL"))
        #expect(text.contains("AttributeGraph +0x306b4"))
        #expect(CrashDiagnosticsLog.report([], version: "1", build: "2").contains("No crashes recorded."))
    }
}
