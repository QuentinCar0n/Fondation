import Foundation
import Testing
@testable import FondationKit

@Suite struct AccountMachinesTests {
    let api = AccountAPI(base: URL(string: "http://x")!)

    func host(_ id: String, _ name: String, os: String = "macos", online: Bool = true) throws -> AccountHostRecord {
        try api.decode(AccountHostRecord.self, Data("""
        {"id":"\(id)","name":"\(name)","os":"\(os)","arch":"arm64","version":"1","noise_pub":"","sign_pub":"","code":"C",
         "online":\(online),"created_at":"2026-12-14T10:00:00Z","approved_at":"2026-12-14T10:00:00Z"}
        """.utf8))
    }

    func device(_ id: String, _ name: String, platform: String, status: String = "approved", current: Bool = false) throws -> AccountDeviceRecord {
        try api.decode(AccountDeviceRecord.self, Data("""
        {"id":"\(id)","name":"\(name)","platform":"\(platform)","noise_pub":"","sign_pub":"","status":"\(status)",
         "approval_code":"1234 5678","created_at":"2026-12-14T10:00:00Z","is_current":\(current)}
        """.utf8))
    }

    @Test func macHostAndMacAppBecomeOneRow() throws {
        let list = AccountMachines.merge(
            hosts: [try host("h1", "MacBook Pro M5 Max"), try host("h2", "build-box", os: "linux", online: false)],
            devices: [try device("d1", "macbook pro m5 max ", platform: "macos"),
                      try device("d2", "iPhone", platform: "ios", current: true),
                      try device("d3", "Old iPad", platform: "ipados", status: "revoked"),
                      try device("d4", "New Mac", platform: "macos", status: "pending")])
        #expect(list.map(\.name) == ["iPhone", "build-box", "MacBook Pro M5 Max", "New Mac"])
        #expect(list[0].isCurrent && list[0].symbol == "iphone")
        #expect(list[1].symbol == "server.rack" && list[1].device == nil)
        #expect(list[2].host?.id == "h1" && list[2].device?.id == "d1" && list[2].symbol == "laptopcomputer")
        #expect(list[3].isPending && list[3].detail(phase: nil) == ApprovalCandidate.Problem.missingKeys.text)
        #expect(list[1].detail(phase: nil).hasPrefix("Offline · Linked"))
        #expect(list[2].detail(phase: .online).hasPrefix("Connected · Linked"))
    }

    @Test func anIPhoneNeverPairsWithAHost() throws {
        let list = AccountMachines.merge(hosts: [try host("h1", "iPhone")], devices: [try device("d1", "iPhone", platform: "ios")])
        #expect(list.count == 2)
    }
}
