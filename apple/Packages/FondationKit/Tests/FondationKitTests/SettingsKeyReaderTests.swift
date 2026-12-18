import Foundation
import Testing

/// Every Mac settings key (`enum Pref` in apple/Apps/FondationMac/Sources/SettingsPrefs.swift) has a
/// reader outside the settings pages, or is listed below with the reason it has none. A new row
/// that writes a key nothing reads fails here (UI audit 2026-12-17, item 7: about 110 placebo rows).
///
/// A reader is any Swift file of the Mac app, the iOS app or FondationKit, other than the settings
/// pages (`Settings*.swift`, `W4Settings*.swift`, `T3SettingsView.swift`), that names `Pref.<name>`,
/// the raw key string, or for a key shared with FondationKit `SharedPrefs.<name>` or one of its
/// `SharedPrefs` helpers. `SettingsPrefs.swift` counts, except its own declarations (it holds
/// helpers such as `SnoozeOption.load()`).
struct SettingsKeyReaderTests {
    /// Keys whose only consumer is a settings page or logic that lives in a settings file.
    static let settingsOnly: [String: String] = [
        "language": "applied through AppleLanguages by the General page",
        "snapshots": "read by the SnapShot capture in SettingsSnapShots.swift",
        "providerHealthInterval": "read by BackgroundActivity and the Providers health loop",
        "backgroundProfile": "read by BackgroundActivity (SettingsBackgroundActivity.swift)",
        "selectedProvider": "the Providers page's own selection",
        "fallbackModel": "sent to the daemon KV settings.fallbackModel by the Threads page",
        "textGenerationModel": "sent to the daemon title setting by the Threads page",
        "threadTitleInstructions": "sent to the daemon title setting by the Threads page",
        "autoSettleMerged": "legacy local value, copied once to the daemon KV, then deleted",
        "autoSettleInactive": "legacy local value, copied once to the daemon KV, then deleted",
        "autoSettleDays": "legacy local value, copied once to the daemon KV, then deleted",
        "keepThreadsWithPR": "legacy local value, copied once to the daemon KV, then deleted",
        "browserAgentAccess": "legacy local value, copied once to the daemon KV, then deleted",
        "worktreeSubmodules": "sent to the daemon KV settings.worktreeSubmodules by the Worktrees page",
        "hideAccounts": "the Source control page's account visibility",
        "environmentsView": "the Environments page's map or list view",
        "browserProfiles": "the Browser page's profiles (cookie import, clear data)",
        "browserDefaultProfile": "the Browser page's profiles (cookie import, clear data)",
        "deleteBrowserArtifactsDays": "used by Maintenance > Delete now",
        "deleteLogsDays": "used by Maintenance > Delete now",
        "lastCleanup": "Maintenance > Delete now's last report",
        "simlock": "gates adding Simlock hosts in Settings > Devices (SettingsDeviceHosts.swift)",
        "previewTunnel": "on the Sharing & access page, left as is while pairing work changes that page",
    ]

    /// Keys whose row is hidden with `.unwiredSetting(_:)` until a consumer exists (value kept).
    static let hidden: [String: String] = [
        "timeFormat": "no shared timestamp formatter",
        "contrast": "theme colors take no contrast factor",
        "glassOpacity": "fixed materials",
        "htmlPreviewWidth": "no inline HTML preview in chats",
        "effortDisplay": "no bars style for the effort",
        "renderMath": "no LaTeX typesetting",
        "uiFontFamily": "no app-wide font setting",
        "uiFontSize": "no app-wide font scale",
        "monoFontFamily": "code views use SF Mono",
        "codeFontSize": "code views use fixed sizes",
        "panelAnimationMs": "fixed panel animations",
        "envIdentification": "no Dev or Nightly artwork",
        "composerContext": "the composer does not read it",
        "separateFonts": "the composer and terminal use fixed fonts",
        "promptFontFamily": "the composer uses a fixed font",
        "terminalFontFamily": "the terminal uses a fixed font",
        "promptFontSize": "the composer uses a fixed size",
        "terminalFontSize": "the terminal uses a fixed size",
        "richTextComposer": "no Markdown editor in the composer",
        "openSubagentsIn": "subagent links do not read it",
        "toolCallsInChat": "no tool call filter in the timeline",
        "screenReaderAnnouncements": "no screen reader announcements",
        "screenReaderWindowTitle": "no status window title",
        "diffColors": "diff colors are fixed tokens shared with error text",
        "openPanelsProactively": "panels never open on their own",
        "openPRsInApp": "pull request links follow Open links in",
        "micOrder": "dictation records from the system input",
        "silenceFiltering": "transcription does not read it",
        "cleanupTranscripts": "no transcript cleanup pass",
        "compactIdleThreads": "no scheduled compaction in the daemon",
        "resumeAfterLimits": "the daemon does not read it",
        "snoozeUntilLimits": "the daemon does not read it",
        "textGenerationEffort": "the title setting has no effort",
        "responseStreaming": "every response streams the same way",
        "autoShowPreview": "the floating preview does not read it",
        "recordingFps": "browser recordings do not read it",
        "recordKeys": "browser recordings do not read it",
        "recordMouse": "browser recordings do not read it",
        "browserViewport": "new tabs use a fixed viewport",
        "browserViewportW": "new tabs use a fixed viewport",
        "browserViewportH": "new tabs use a fixed viewport",
        "browserZoom": "new tabs use a fixed zoom",
        "browserAppearance": "new tabs use a fixed appearance",
        "deviceHub": "the Device panel is always on",
        "agentDeviceAccess": "agent device tools do not read it",
        "deviceSources": "the Device panel lists local simulators only",
        "autoPull": "each project's own switch applies",
        "removeAgentCredits": "merges do not edit commit messages",
        "gitEnabled": "git features do not read it",
        "commitWriting": "commit text generation does not read it",
        "commitInstructions": "commit text generation does not read it",
        "followPRTemplates": "pull request text generation does not read it",
        "worktreeLocation": "the daemon uses its own worktree folder",
        "worktreeFromRemote": "the daemon does not read it",
        "worktreeBranchNaming": "the daemon does not read it",
        "worktreeBranchPrefix": "the daemon does not read it",
        "worktreeBranchInstructions": "the daemon does not read it",
        "worktreeDeleteWithThreads": "the daemon does not read it",
        "worktreeDeleteMerged": "the daemon does not read it",
        "worktreeKeepDirty": "the daemon does not read it",
        "worktreeSettledDays": "the daemon does not read it",
        "worktreeDeleteUnchanged": "the daemon does not read it",
        "worktreeKeepWhen": "the daemon does not read it",
        "providerUpdateChecks": "provider update checks do not read it",
        "linkedEnvironments": "machine links do not read it",
        "mcpGateway": "no MCP gateway",
        "fastWorktreeCheckout": "no cached worktree checkout",
        "agentFeedback": "no agent feedback tool",
    ]

    struct Key {
        let name: String
        let raw: String?
        let alias: String?
    }

    static var declaration: NSRegularExpression {
        try! NSRegularExpression(pattern: #"^\s*static let (\w+) = (?:"([^"]+)"|SharedPrefs\.(\w+))"#)
    }

    static var appleRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        // Tests/FondationKitTests/<file> under apple/Packages/FondationKit: five components up is apple/.
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url
    }

    static func match(_ line: String) -> Key? {
        let ns = line as NSString
        guard let m = declaration.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func group(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
        return Key(name: group(1)!, raw: group(2), alias: group(3))
    }

    /// The keys of `enum Pref`.
    static func keys() throws -> [Key] {
        let text = try String(contentsOf: appleRoot.appendingPathComponent("Apps/FondationMac/Sources/SettingsPrefs.swift"), encoding: .utf8)
        guard let start = text.range(of: "enum Pref {"), let end = text.range(of: "\n}\n", range: start.upperBound..<text.endIndex) else { return [] }
        return text[start.upperBound..<end.lowerBound].split(separator: "\n").compactMap { match(String($0)) }
    }

    /// `SharedPrefs` helper names by the alias they read ("wordWrap" -> ["wrapsLines"]).
    static func helpers() throws -> [String: [String]] {
        let text = try String(contentsOf: appleRoot.appendingPathComponent("Packages/FondationKit/Sources/FondationKit/SharedPrefs.swift"), encoding: .utf8)
        let rx = try NSRegularExpression(pattern: #"public static func (\w+)\([^)]*\)[^{]*\{([^}]*)\}"#)
        var out: [String: [String]] = [:]
        let ns = text as NSString
        for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            let body = ns.substring(with: m.range(at: 2))
            for word in body.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }) {
                out[String(word), default: []].append(name)
            }
        }
        return out
    }

    static func isSettingsPage(_ url: URL) -> Bool {
        guard url.path.contains("/Apps/FondationMac/") else { return false }
        let name = url.lastPathComponent
        if name == "SettingsPrefs.swift" { return false }
        return name == "T3SettingsView.swift" || name.hasPrefix("Settings") || name.hasPrefix("W4Settings")
    }

    /// Text of every file that can hold a reader.
    static func readerTexts() throws -> [String] {
        var out: [String] = []
        for dir in ["Apps/FondationMac/Sources", "Apps/FondationMobile/Sources", "Packages/FondationKit/Sources"] {
            let root = appleRoot.appendingPathComponent(dir)
            guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walk where url.pathExtension == "swift" {
                if isSettingsPage(url) || url.lastPathComponent == "SharedPrefs.swift" { continue }
                var text = try String(contentsOf: url, encoding: .utf8)
                if url.lastPathComponent == "SettingsPrefs.swift" {
                    text = text.split(separator: "\n", omittingEmptySubsequences: false).filter { match(String($0)) == nil }.joined(separator: "\n")
                }
                out.append(text)
            }
        }
        return out
    }

    static func hasReader(_ key: Key, texts: [String], helpers: [String: [String]]) -> Bool {
        var patterns = [#"\bPref\.\#(key.name)\b"#]
        if let raw = key.raw { patterns.append(NSRegularExpression.escapedPattern(for: "\"\(raw)\"")) }
        if let alias = key.alias {
            patterns.append(#"\bSharedPrefs\.\#(alias)\b"#)
            for h in helpers[alias] ?? [] { patterns.append(#"\bSharedPrefs\.\#(h)\("#) }
        }
        let rx = try! NSRegularExpression(pattern: patterns.joined(separator: "|"))
        return texts.contains { rx.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil }
    }

    @Test func everySettingsKeyHasAReaderOrAReason() throws {
        let keys = try Self.keys()
        #expect(keys.count > 100, "SettingsPrefs.swift was not parsed")
        let texts = try Self.readerTexts()
        let helpers = try Self.helpers()
        let names = Set(keys.map(\.name))
        for key in keys {
            let read = Self.hasReader(key, texts: texts, helpers: helpers)
            let listed = Self.settingsOnly[key.name] != nil || Self.hidden[key.name] != nil
            #expect(read || listed, "Pref.\(key.name) is written by Settings but nothing reads it: wire a consumer, or hide the row with .unwiredSetting(_:) and list it here")
            #expect(!(read && listed), "Pref.\(key.name) has a reader now: remove it from SettingsKeyReaderTests (and show its row again if it was hidden)")
        }
        for name in Set(Self.settingsOnly.keys).union(Self.hidden.keys) {
            #expect(names.contains(name), "\(name) is listed but is no longer a Pref key")
        }
    }
}
