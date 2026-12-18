import Foundation
import Testing
@testable import FondationKit

/// `EnvironmentDescriptor.extensions` is additive: an older daemon sends none, a newer one a
/// list of `{ id, version }`.
struct EnvironmentExtensionsTests {
    private func descriptor(_ extra: String) throws -> EnvironmentDescriptor {
        let json = """
        {"environment_id":"env_1","name":"Mac","hostname":"mac","os":"macos","arch":"aarch64",
         "always_on":true,"protocol_version":1,"daemon_version":"0.1","idle_rss_kb":1,
         "routes":[],"capabilities":["triage"]\(extra)}
        """
        return try JSONDecoder().decode(EnvironmentDescriptor.self, from: Data(json.utf8))
    }

    @Test func olderDaemonSendsNoExtensions() throws {
        let env = try descriptor("")
        #expect(env.extensions == nil)
        #expect(env.capabilities == ["triage"])
    }

    @Test func extensionsDecodeWithTheirVersion() throws {
        let env = try descriptor(#","extensions":[{"id":"simulators","version":"1.2.0"}]"#)
        #expect(env.extensions == [ExtensionDescriptor(id: "simulators", version: "1.2.0")])
    }
}
