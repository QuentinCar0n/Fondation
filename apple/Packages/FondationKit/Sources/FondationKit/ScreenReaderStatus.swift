import Foundation

/// Mac Settings > Chat > Screen reader: what VoiceOver hears from the open thread
/// (`pref.chat.srAnnouncements`) and the status at the start of the window title (`pref.chat.srWindowTitle`).
public enum ScreenReaderAnnouncements: String, Sendable, CaseIterable {
    case off
    /// A turn starting, needing the user, and ending.
    case status
    /// Also what the agent writes before its last message.
    case statusAndMessages
    /// Also each step (commands, edits, searches).
    case everything

    public static let key = "pref.chat.srAnnouncements"
    public static let windowTitleKey = "pref.chat.srWindowTitle"

    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .status }
}

public enum ScreenReaderStatus {
    /// What the thread waits for or does, nil when it rests.
    public static func status(runKind: String, pendingApprovals: UInt32, pendingRequestKind: String?) -> String? {
        if pendingApprovals > 0 || pendingRequestKind == "approval" { return "Needs approval" }
        if runKind == "awaiting_input" || pendingRequestKind != nil { return "Needs input" }
        switch runKind {
        case "starting", "running", "awaiting_checkpoint": return "Working"
        case "compacting": return "Compacting"
        case "paused_usage_limit": return "Usage limit"
        case "failed": return "Failed"
        default: return nil
        }
    }

    /// "Needs approval - Fix login", or the thread name alone when it rests.
    public static func windowTitle(status: String?, threadTitle: String) -> String {
        guard let status else { return threadTitle }
        return threadTitle.isEmpty ? status : "\(status) - \(threadTitle)"
    }

    /// What VoiceOver says when the open thread goes from `old` to `new` (same thread).
    public static func announcements(oldStatus: String?, newStatus: String?, oldItems: [TurnItem], newItems: [TurnItem],
                                     mode: ScreenReaderAnnouncements) -> [String] {
        guard mode != .off else { return [] }
        var out: [String] = []
        if oldStatus != newStatus {
            switch newStatus {
            case "Working" where oldStatus == nil: out.append("Agent started")
            case "Needs approval", "Needs input", "Failed", "Usage limit": out.append(newStatus ?? "")
            case nil: out.append("Agent finished")
            default: break
            }
        }
        guard mode != .status else { return out }
        // Rows that just finished: new and complete, or a reply that stopped streaming.
        // Or a finished reply that got one more paragraph: only that paragraph is new.
        var before: [String: TurnItem] = [:]
        for it in oldItems { before[it.id] = it }
        func added(_ it: TurnItem) -> String? {
            guard let was = before[it.id], was.kind.streaming != true else { return it.kind.text }
            guard let text = it.kind.text, let old = was.kind.text, text.hasPrefix(old) else { return nil }
            return String(text.dropFirst(old.count))
        }
        let finished = newItems.filter { it in
            guard it.kind.streaming != true else { return false }
            guard let was = before[it.id] else { return true }
            return was.kind.streaming == true || (it.kind.type == "assistant_message" && it.kind.text != was.kind.text)
        }
        let lastAnswer = newItems.last { $0.kind.type == "assistant_message" }?.id
        var steps: [String] = []
        for it in finished {
            switch it.kind.type {
            case "assistant_message" where newStatus != nil || it.id != lastAnswer:
                if let text = added(it)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    steps.append(String(text.prefix(400)))
                }
            case "media":
                if let line = it.kind.mediaLine { steps.append(line) }
            case "command_execution" where mode == .everything:
                steps.append("Ran \(it.kind.command ?? "a command")")
            case "file_change" where mode == .everything:
                steps.append("Edited \(((it.kind.path ?? "a file") as NSString).lastPathComponent)")
            case "file_search", "web_search" where mode == .everything:
                steps.append("Searched \(it.kind.query ?? "")")
            case "dynamic_tool", "mcp_tool_call" where mode == .everything:
                steps.append("Used \(it.kind.name ?? "a tool")")
            default: break
            }
        }
        // Steps first, then the status change that followed them.
        return steps + out
    }
}
