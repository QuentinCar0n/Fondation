import Foundation
import Testing
@testable import FondationKit

/// The working row shows the Claude hook that runs now, and nothing once it ends.
@Suite struct ProviderHookStatusTests {
    @Test func decodesTheDaemonListAndPicksTheHookStatus() throws {
        let json = #"[{"key":"pi","text":"Indexing"},{"key":"claude_hook","text":"Running Stop hook"}]"#
        let statuses = try JSONDecoder().decode([ProviderExtensionStatus].self, from: Data(json.utf8))
        #expect(ProviderHookStatus.text(statuses) == "Running Stop hook")
    }

    @Test func noHookRunningGivesNoText() {
        #expect(ProviderHookStatus.text([]) == nil)
        #expect(ProviderHookStatus.text([.init(key: "pi", text: "Indexing")]) == nil)
        #expect(ProviderHookStatus.text([.init(key: "claude_hook", text: "")]) == nil)
    }
}
