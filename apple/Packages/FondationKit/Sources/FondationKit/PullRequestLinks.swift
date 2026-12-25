import Foundation
#if os(macOS)
import AppKit
#endif

/// Pull request links in replies and Markdown (Mac Settings > Diffs > "Open pull requests in Fondation",
/// key `pref.pr.openInApp`, on by default): a click opens the pull request page of the app instead of the
/// git host. ⌘-click still opens the link like any other.
public enum PullRequestLinks {
    public static let openInAppKey = "pref.pr.openInApp"

    /// Pull request number of a web link: `https://host/owner/repo/pull/7` (GitHub, Gitea, Forgejo) or
    /// `https://host/group/repo/-/merge_requests/7` (GitLab). Nil for any other link.
    public static func number(in url: URL) -> UInt64? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        for marker in ["pull", "pulls", "merge_requests"] {
            guard let i = parts.firstIndex(of: marker), i >= 2, i + 1 < parts.count else { continue }
            if let n = UInt64(parts[i + 1]), n > 0 { return n }
        }
        return nil
    }

    /// The setting, on unless turned off.
    public static var opensInApp: Bool {
        UserDefaults.standard.object(forKey: openInAppKey) as? Bool ?? true
    }

    /// Opens `url` in the app's pull request page when it is a pull request link and the setting is on.
    /// The app (ActivityRoute) selects the pull request whose URL matches.
    @MainActor public static func openInApp(_ url: URL) -> Bool {
        #if os(macOS)
        guard opensInApp, !NSEvent.modifierFlags.contains(.command), let n = number(in: url) else { return false }
        NotificationCenter.default.post(name: PullRequestsSurfaceView.openActivityNotification, object: nil,
                                        userInfo: ["kind": "pr", "number": n, "url": url.absoluteString])
        return true
        #else
        return false
        #endif
    }
}

/// "Open pull requests and changes panels proactively" (Mac Settings > Diffs, key
/// `pref.pr.openPanelsProactively`, on by default): Changes at the first file a turn edits, then the panel
/// a finished turn opens on its own.
public enum ProactivePanels {
    public enum Panel: Equatable, Sendable { case pullRequest, changes }

    public static let key = "pref.pr.openPanelsProactively"
    /// Changes opens for edits to at least 3 files or 50 lines.
    public static let minFiles = 3
    public static let minLines = 50

    /// A linked pull request first, otherwise Changes for a large enough edit, otherwise nothing.
    public static func panel(hasLinkedPullRequest: Bool, files: Int, lines: Int) -> Panel? {
        if hasLinkedPullRequest { return .pullRequest }
        return files >= minFiles || lines >= minLines ? .changes : nil
    }

    /// The run `runId` has edited a file. Read from the end: the running turn is the last one.
    public static func edits(_ items: [TurnItem], runId: String) -> Bool {
        for it in items.reversed() where !it.hasToolRunId {
            if it.runId != runId { return false }
            if it.kind.type == "file_change" { return true }
        }
        return false
    }

    /// Files and lines the run `runId` changed, from its file change rows.
    public static func changes(of items: [TurnItem], runId: String) -> (files: Int, lines: Int) {
        var paths = Set<String>()
        var lines = 0
        for it in items where it.runId == runId && it.kind.type == "file_change" {
            paths.insert(it.kind.path ?? it.id)
            lines += Int(it.kind.added ?? 0) + Int(it.kind.removed ?? 0)
        }
        return (paths.count, lines)
    }
}

/// "Open subagents and side chats in" (Mac Settings > Chat, key `pref.chat.openSubagentsIn`): where a
/// click on a subagent or side chat of the open thread shows it. ⌘-click always opens the main view.
public enum ChildThreadPlacement: Equatable, Sendable {
    case mainView, subagentsPanel, sideChatPanel

    public static let key = "pref.chat.openSubagentsIn"

    /// `isChild`: the thread is a subagent or side chat of the open thread (others always open in the
    /// main view). `isSideChat`: it is a side chat.
    public static func placement(stored: String?, isChild: Bool, isSideChat: Bool, commandHeld: Bool) -> Self {
        guard isChild, !commandHeld, (stored ?? "panel") == "panel" else { return .mainView }
        return isSideChat ? .sideChatPanel : .subagentsPanel
    }
}
