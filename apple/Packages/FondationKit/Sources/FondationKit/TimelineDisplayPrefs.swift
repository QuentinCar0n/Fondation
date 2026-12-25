import Foundation

/// "Tool calls in chat" (Mac Settings > Chat > Activity, key `pref.chat.toolCalls`): which tool rows
/// the timeline keeps. Approvals, questions, errors and every other standalone row always show.
public enum ToolCallsInChat: String, Sendable, CaseIterable {
    /// Every command, edit and search.
    case showAll
    /// Finished tool calls that succeeded leave; failures and running ones stay.
    case hideSuccessful
    /// Only final answers: tool calls, reasoning and the replies written between them leave.
    case zen

    public static let key = "pref.chat.toolCalls"

    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .showAll }
}

public enum TimelineToolCallFilter {
    /// Item types that are a tool call ("Worked for" fold rows).
    static let toolTypes: Set<String> = ["command_execution", "file_change", "file_search", "web_search", "dynamic_tool", "mcp_tool_call"]
    static let failedStatuses: Set<String> = ["failed", "error", "declined", "cancelled", "canceled", "denied"]
    static let runningStatuses: Set<String> = ["running", "in_progress", "inProgress", "pending", "starting"]

    /// A tool call row. MCP app cards are their own rows and stay.
    public static func isToolCall(_ item: TurnItem) -> Bool {
        toolTypes.contains(item.kind.type) && !item.isMcpCard
    }

    /// The tool call ended with an error (non-zero exit, failed or declined status).
    public static func failed(_ item: TurnItem) -> Bool {
        if item.kind.type == "command_execution" { return (item.kind.exitCode ?? 0) != 0 }
        return failedStatuses.contains(item.kind.status ?? "")
    }

    /// The tool call is still running: a command of the working run that has not ended, or a
    /// running status.
    public static func running(_ item: TurnItem, workingRunId: String?) -> Bool {
        if item.kind.type == "command_execution" {
            return item.stepState == .running && item.runId == workingRunId
        }
        return runningStatuses.contains(item.kind.status ?? "")
    }

    /// The items the open chat shows, with the setting of now.
    public static func shownNow(_ page: TimelinePage) -> [TurnItem] {
        visible(page.items, mode: ToolCallsInChat(stored: UserDefaults.standard.string(forKey: ToolCallsInChat.key)),
                workingRunId: page.thread.runState.runId)
    }

    /// Items the timeline shows for `mode`.
    public static func visible(_ items: [TurnItem], mode: ToolCallsInChat, workingRunId: String?) -> [TurnItem] {
        switch mode {
        case .showAll:
            return items
        case .hideSuccessful:
            return items.filter { !isToolCall($0) || failed($0) || running($0, workingRunId: workingRunId) }
        case .zen:
            // The last assistant message of each run is its final answer; earlier ones are progress notes.
            var lastAnswer: [String: String] = [:]
            for it in items where it.kind.type == "assistant_message" { lastAnswer[it.runId] = it.id }
            return items.filter { it in
                if isToolCall(it) { return false }
                switch it.kind.type {
                case "reasoning": return false
                case "assistant_message": return lastAnswer[it.runId] == it.id
                default: return true
                }
            }
        }
    }
}

/// "Response streaming" (Mac Settings > Threads > Text generation, key `pref.threads.responseStreaming`):
/// how much of a reply that is still streaming the timeline shows. The default is `live`, like the iPhone:
/// a reply written as one long paragraph (a status log, "Step N done.") showed nothing at all under
/// `paragraph` until the turn ended, so the Mac looked stuck on "Working" while the iPhone streamed it.
public enum ResponseStreaming: String, Sendable, CaseIterable {
    /// The text as it arrives (the iPhone behavior).
    case live
    /// Nothing until the agent finishes its turn.
    case turn
    /// Each paragraph or code block once it is complete.
    case paragraph

    public static let key = "pref.threads.responseStreaming"

    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .live }

    /// The part of a streaming reply to show now.
    public func visibleText(_ text: String) -> String {
        switch self {
        case .live: return text
        case .turn: return ""
        case .paragraph: return Self.finishedBlocks(text)
        }
    }

    /// Text up to the end of the last complete block: a paragraph followed by a blank line, or a code
    /// block whose closing fence has arrived. An open code fence hides everything after it.
    public static func finishedBlocks(_ text: String) -> String {
        var end = text.startIndex
        var inFence = false
        var lineStart = text.startIndex
        var previousBlank = true
        while lineStart < text.endIndex {
            guard let newline = text[lineStart...].firstIndex(of: "\n") else { break }
            let line = text[lineStart..<newline]
            let after = text.index(after: newline)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                if !inFence { end = after }
                previousBlank = false
            } else if !inFence {
                if trimmed.isEmpty {
                    if !previousBlank { end = lineStart }
                    previousBlank = true
                } else {
                    previousBlank = false
                }
            }
            lineStart = after
        }
        return String(text[..<end]).trimmingCharacters(in: .newlines)
    }
}
