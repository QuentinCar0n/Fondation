import Foundation
import Testing
@testable import FondationKit

/// `GET /api/devices/hosts` as the daemon writes it (device_hosts.rs `HostEntry`).
struct DeviceHostsTests {
    @Test func decodesReadyAndUnreachableHosts() throws {
        let json = """
        {"hosts":[
          {"id":"ssh://ci@mini","kind":"ssh","label":"mini","status":"ready","message":null,
           "devices":[{"id":"A","name":"iPhone","platform":"ios","runtime":"iOS 27.2","state":"Booted","is_available":true}]},
          {"id":"s1","kind":"simlock","label":"Lab gateway","status":"unreachable","message":"The gateway did not answer.","devices":[]}
        ]}
        """
        let list = try JSONDecoder().decode(DeviceHostList.self, from: Data(json.utf8))
        #expect(list.hosts.count == 2)
        #expect(list.hosts[0].reachable)
        #expect(list.hosts[0].kindTitle == "SSH")
        #expect(list.hosts[0].devices.first?.name == "iPhone")
        #expect(!list.hosts[1].reachable)
        #expect(list.hosts[1].kindTitle == "Simlock")
        #expect(list.hosts[1].message == "The gateway did not answer.")
    }
}
