import Testing
@testable import FondationKit

/// Review focus 5: saved panel tabs and shortcuts use these keys and letters. Byte-identical to
/// the former `enum RightSurface` (key, shortcut letter, `rawValue` as title).
@MainActor
struct MacSurfaceKeysTests {
    @Test func builtinSurfaceKeysAndLettersAreStable() {
        let core = SurfaceDescriptor.macCore
        #expect(core.map(\.id) == ["browser", "terminal", "files", "diff", "pr", "linked", "mdevice", "sidechat", "agents"])
        #expect(core.map { $0.shortcutLetter ?? "" } == ["R", "T", "F", "D", "P", "L", "M", "S", "G"])
        #expect(core.map(\.title) == ["Browser", "Terminal", "Files", "Diff", "Pull request", "Linked items", "Device", "Side chat", "Subagents"])
        #expect(core.allSatisfy { $0.extensionId == nil && $0.platforms == [.macos] })
    }

    @Test func registryListsTheMacPanelInDisplayOrder() {
        let r = ContributionRegistry()
        r.registerMacCoreSurfaces()
        r.registerMacCoreSurfaces() // idempotent
        #expect(r.surfaces(.macos, catalog: nil).map(\.id) == ["diff", "files", "terminal", "browser", "pr", "linked", "mdevice", "sidechat", "agents"])
        #expect(r.surfaces(.ios, catalog: nil).isEmpty)
    }
}
