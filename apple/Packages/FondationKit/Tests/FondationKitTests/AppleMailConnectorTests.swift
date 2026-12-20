import Foundation
import Testing
@testable import FondationKit

@Suite struct AppleMailConnectorTests {
    private func decode(_ json: String) throws -> AppleMailState {
        try JSONDecoder().decode(AppleMailState.self, from: Data(json.utf8))
    }

    @Test func decodesTheDaemonsOverview() throws {
        let s = try decode(#"""
            {"enabled":true,"status":"ok","all_accounts":false,"allowed_accounts":["ACC2"],
             "accounts":[{"id":"ACC1","name":"Gmail","address":"me@example.com","allowed":false},
                         {"id":"ACC2","name":"Work","address":null,"allowed":true}]}
            """#)
        #expect(s.readable)
        #expect(s.accounts.map(\.label) == ["Gmail · me@example.com", "Work"])
        #expect(s.accountsSummary == "1 account of 2")
        #expect(s.displayStatus(onMac: true) == .connected)
    }

    @Test func rowStatusOnMacAndIPhone() {
        let off = AppleMailState(enabled: false, status: "ok")
        #expect(off.displayStatus(onMac: true) == .connect)
        #expect(off.displayStatus(onMac: false) == .off)
        let fda = AppleMailState(enabled: true, status: "full_disk_access")
        #expect(fda.displayStatus(onMac: true) == .setUp)
        #expect(fda.displayStatus(onMac: false) == .notAllowed, "nothing to tap on the iPhone")
        #expect(fda.needsFullDiskAccess)
        if case .unavailable = AppleMailState(enabled: true, status: "helper_unavailable").displayStatus(onMac: true) {} else {
            Issue.record("helper down reads unavailable")
        }
    }

    @Test func allAccountsSummary() {
        let s = AppleMailState(enabled: true, status: "ok", accounts: [
            AppleMailAccount(id: "a", name: "A"), AppleMailAccount(id: "b", name: "B"),
        ])
        #expect(s.accountsSummary == "All accounts (2 accounts)")
        #expect(AppleMailState(enabled: true, status: "full_disk_access").accountsSummary
            == "Accounts show once Mail is readable")
    }

    @Test func connectorCopyNamesTheTools() {
        #expect(DeviceConnectorKind.email.title == "Apple Mail")
        #expect(DeviceConnectorKind.email.tools == ["mail_accounts", "mail_search", "mail_read", "mail_send"])
        #expect(DeviceConnectorKind.email.agentReads.contains { $0.contains("approval card") })
    }
}
