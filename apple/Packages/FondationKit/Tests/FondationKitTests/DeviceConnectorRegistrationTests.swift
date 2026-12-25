import EventKit
import Foundation
import Testing
@testable import FondationKit

/// What the app asks the system before it tells the daemon about its connectors.
@MainActor struct DeviceConnectorRegistrationTests {
    /// The system, as the connectors see it: every question is counted, none leaves the test.
    private final class System: DeviceConnectorProviders {
        var asked: [String] = []
        var allowed: Set<DeviceConnectorKind> = []

        override func availability(_ kind: DeviceConnectorKind) -> ConnectorAvailability {
            asked.append("availability \(kind.rawValue)")
            return .available
        }
        override func authorization(_ kind: DeviceConnectorKind, settings: ConnectorSettings) -> ConnectorAuthorization {
            asked.append("permission \(kind.rawValue)")
            return allowed.contains(kind) ? .authorized : .denied
        }
        override func requestAccess(_ kind: DeviceConnectorKind, settings: ConnectorSettings) async -> Bool {
            allowed.insert(kind)
            return true
        }
        override func newEvents() -> EKEventStore {
            asked.append("calendars")
            return super.newEvents()
        }
    }

    /// A daemon that keeps the registrations it gets.
    private final class Daemon: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var puts: [Data] = []

        static var registrations: [[String: String]] {
            lock.withLock { puts }.map { d in
                let body = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
                let rows = body?["connectors"] as? [[String: Any]] ?? []
                return Dictionary(uniqueKeysWithValues: rows.map { ($0["kind"] as? String ?? "", $0["status"] as? String ?? "") })
            }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            if request.httpMethod == "PUT", let body = request.httpBodyStream {
                body.open()
                var data = Data(), part = [UInt8](repeating: 0, count: 4_096)
                while case let n = body.read(&part, maxLength: part.count), n > 0 { data.append(contentsOf: part[..<n]) }
                body.close()
                Self.lock.withLock { Self.puts.append(data) }
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"devices":[],"vault":{"enabled":false,"items":0},"enabled":false,"secrets":[]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private let system = System()
    private let suite = "connector-registration-\(UUID().uuidString)"

    private func service() throws -> DeviceConnectorService {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Daemon.self]
        return DeviceConnectorService(providers: system, defaults: try #require(UserDefaults(suiteName: suite)), session: URLSession(configuration: cfg))
    }

    private func forget() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func rows(_ s: DeviceConnectorService) -> [String: String] {
        Dictionary(uniqueKeysWithValues: s.registration().map { ($0["kind"] as? String ?? "", $0["status"] as? String ?? "") })
    }

    @Test func aConnectorThatIsOffAsksNothingOfTheSystem() throws {
        defer { forget() }
        let s = try service(), told = s.registration()
        #expect(system.asked == [])
        #expect(told.count == DeviceConnectorKind.allCases.count - 1)
        #expect(told.allSatisfy { $0["status"] as? String == "off" && $0["enabled"] as? Bool == false })
    }

    @Test func onlyTheOnesThatAreOnAreAskedAbout() throws {
        defer { forget() }
        let s = try service()
        s.update(.contacts) { $0.enabled = true }
        s.update(.calendar) { $0.enabled = true }
        system.allowed = [.contacts]
        let told = rows(s)
        #expect(told["contacts"] == "connected" && told["calendar"] == "denied" && told["reminders"] == "off")
        #expect(Set(system.asked) == ["availability contacts", "permission contacts", "availability calendar", "permission calendar"])
    }

    /// The page of a connector reads the permission when it opens.
    @Test func thePageOfAConnectorThatIsOffStillAsks() throws {
        defer { forget() }
        let s = try service()
        #expect(s.status(for: .contacts) == .connect)
        #expect(system.asked == ["availability contacts", "permission contacts"])
    }

    @Test func aConnectorTurnedOnIsToldAtOnce() async throws {
        defer { forget() }
        let s = try service()
        s.start(baseURL: try #require(URL(string: "http://127.0.0.1:9")))
        var patience = MediaPatience()
        while Daemon.registrations.isEmpty, try await patience.more() {}
        #expect(Daemon.registrations.first?["contacts"] == "off")
        #expect(system.asked == [])
        await s.connect(.contacts)
        // Without its loop, which tells the daemon every 30 seconds, only the change itself can.
        s.stop()
        patience = MediaPatience()
        while Daemon.registrations.last?["contacts"] != "connected", try await patience.more() {}
        #expect(Daemon.registrations.last?["contacts"] == "connected")
        #expect(!system.asked.contains("permission calendar") && !system.asked.contains("calendars"))
    }
}
