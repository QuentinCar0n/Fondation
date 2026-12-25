import Foundation
import Testing
@testable import FondationKit

@Suite struct DeviceConnectorsTests {
    @Test @MainActor func decodesADaemonRequest() throws {
        let json = #"""
        {"id":"dcr_1","kind":"contacts","tool":"contacts_search","args":{"query":"Test","limit":10},
         "approval":true,"choices":["allow_once","always_thread","deny"],
         "thread_id":"thr_1","thread_title":"Plan my week","summary":"Search your contacts","created_ms":1}
        """#
        let r = try JSONDecoder().decode(DeviceConnectorRequest.self, from: Data(json.utf8))
        #expect(r.connectorKind == .contacts)
        #expect(r.approval)
        #expect(r.args["query"]?.string == "Test")
        #expect(r.args["limit"]?.int == 10)
        #expect(r.promptDetail == "Search: \"Test\"")
        #expect(DeviceConnectorsHost.message(r).contains("Plan my week"))
    }

    @Test func statusLabelsAndWire() {
        #expect(ConnectorDisplayStatus.connect.label == "Connect")
        #expect(ConnectorDisplayStatus.connect.isAction)
        #expect(ConnectorDisplayStatus.setUp.isAction)
        #expect(ConnectorDisplayStatus.items(3).label == "3 items")
        #expect(ConnectorDisplayStatus.items(1).label == "1 item")
        #expect(!ConnectorDisplayStatus.connected.isAction)
        #expect(ConnectorDisplayStatus.connected.wire == "connected")
        #expect(ConnectorDisplayStatus.unavailable("x").wire == "unavailable")
        #expect(ConnectorDisplayStatus.connect.wire == "needs_permission")
    }

    @Test func settingsDecodeWithMissingKeys() throws {
        let s = try JSONDecoder().decode(ConnectorSettings.self, from: Data(#"{"enabled":true}"#.utf8))
        #expect(s.enabled)
        #expect(s.contactEmails && s.contactPhones)
        #expect(!s.precise)
        #expect(s.healthTypes.count == HealthType.allCases.count)
    }

    @Test func logLineReadsLikeTheSpec() throws {
        let now = Date()
        let ms = Int64((now.timeIntervalSince1970 - 125) * 1000)
        let json = #"{"id":"l1","at_ms":\#(ms),"kind":"calendar","tool":"calendar_events","device_name":"Mac","thread_id":"t","thread_title":"Thread X","outcome":"ok","summary":"Read 3 events"}"#
        let e = try JSONDecoder().decode(ConnectorAccessLogEntry.self, from: Data(json.utf8))
        #expect(e.line(now: now) == "Read 3 events · 2m ago · Thread X")
    }

    @Test func gatedConnectorsAreHonest() async {
        let p = await DeviceConnectorProviders()
        let email = await p.availability(.email)
        // Apple Mail is served by the daemon and its helper (AppleMailConnector).
        if case .available = email {} else { Issue.record("Apple Mail must be available") }
        #if os(macOS)
        let health = await p.availability(.health)
        if case .unavailable = health {} else { Issue.record("Health is unavailable on Mac") }
        let fin = await p.availability(.finances)
        if case .unavailable = fin {} else { Issue.record("Finances is unavailable on Mac") }
        #endif
    }

    /// The vault count is the daemon's sentence, as it is: the app never adds a total of its own (#2).
    @Test func vaultCountIsTheDaemonsLabel() throws {
        func source(_ extra: String, status: String = "connected") throws -> PasswordSourceInfo {
            let json = #"{"id":"onepass","title":"OnePass","enabled":true,"status":"\#(status)","status_label":"\#(status)","items":12\#(extra)}"#
            return try JSONDecoder().decode(PasswordSourceInfo.self, from: Data(json.utf8))
        }
        let partial = try source(#","vaults":1,"vaults_visible":1,"vaults_total":5,"vaults_missing":4,"vaults_label":"1 of 5 vaults exposed""#)
        #expect(partial.line == "12 items · 1 of 5 vaults exposed" && partial.hidesVaults)
        let all = try source(#","vaults_visible":1,"vaults_total":1,"vaults_missing":0,"vaults_label":"All vaults exposed (1)""#)
        #expect(all.line == "12 items · All vaults exposed (1)" && !all.hidesVaults)
        let unknown = try source(#","vaults_visible":2,"vaults_total":null,"vaults_missing":null,"vaults_label":"2 vaults exposed, total unknown""#)
        #expect(unknown.line == "12 items · 2 vaults exposed, total unknown" && !unknown.hidesVaults)
        // An older daemon says nothing about vaults: neither does the app.
        let old = try source("")
        #expect(old.vaultsLabel == nil && old.line == "12 items · connected" && !old.hidesVaults)
        let locked = try source(#","vaults_missing":4,"vaults_label":"1 of 5 vaults exposed""#, status: "locked")
        #expect(locked.isLocked && !locked.hidesVaults && locked.line == "locked")
    }

    @Test func decodesPasswordSources() throws {
        let json = #"""
        {"sources":[
          {"id":"vault","title":"Fondation vault","enabled":true,"status":"setup","status_label":"Set up","items":0},
          {"id":"onepass","title":"OnePass","enabled":true,"status":"connected","status_label":"Connected","items":12,"vaults":1,"checked_ms":1,"server":"onepass"},
          {"id":"onepassword","title":"1Password","enabled":false,"status":"cli_missing","status_label":"CLI not installed","items":null,"cli_installed":false,"brew_installed":true}
        ]}
        """#
        struct DTO: Decodable { let sources: [PasswordSourceInfo] }
        let s = try JSONDecoder().decode(DTO.self, from: Data(json.utf8)).sources
        #expect(s.map(\.line) == ["Set up", "12 items · Connected", "CLI not installed"])
        #expect(s[2].steps.count == 4)
        #expect(s[2].brewInstalled == true)
        let t = PasswordSourceTest(status: "connected", statusLabel: "Connected", items: 3, vaults: 1)
        #expect(t.summary == "Connected · 1 vault · 3 items")
    }

    @Test func onePasswordPromptDetail() {
        let r = DeviceConnectorRequest(id: "r", kind: "passwords", tool: "onepassword_get", args: ["item": .string("GitHub"), "field": .string("token")], approval: true, choices: ["allow_once", "deny"], threadId: nil, threadTitle: nil, summary: "Use a field")
        #expect(r.promptDetail == "1Password item: GitHub · Field: token")
    }
}
