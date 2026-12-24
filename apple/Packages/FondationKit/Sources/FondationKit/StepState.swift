import SwiftUI

// Where one step of a turn stands (issues #7 and #9): read from the exit code and the duration of a
// command, and from the status of a tool or an edit. One place for the words of the live line, the
// panel of a command and the mark of each step row.

public enum StepState: Equatable, Sendable {
    case running, done, failed, stopped
}

public extension TurnItem {
    /// nil for what is not a step, or for a step whose provider gives no state (a search).
    var stepState: StepState? {
        switch kind.type {
        case "command_execution":
            if let code = kind.exitCode { return code == 0 ? .done : .failed }
            // A stopped command keeps no exit code, only the time it took.
            return kind.durationMs == nil ? .running : .stopped
        case "dynamic_tool", "mcp_tool_call", "subagent", "file_change":
            switch kind.status ?? "" {
            case "running", "in_progress", "inProgress", "starting", "waiting_for_input", "waiting_for_slot", "waiting_to_start": return .running
            case "failed", "error": return .failed
            case "cancelled", "stopped", "interrupted": return .stopped
            case "": return nil
            default: return .done
            }
        default: return nil
        }
    }
}

public enum CommandOutputWords {
    /// What the panel of an opened command says while it holds no output.
    public static func empty(_ item: TurnItem) -> String {
        switch item.stepState {
        case .running?: return "Running, no output yet"
        case .stopped?: return "Stopped"
        case .failed?: return "Exit code \(item.kind.exitCode ?? 1)"
        default: return "No output."
        }
    }

    /// Above an output whose beginning is no longer kept.
    public static let cut = "Earlier output not shown"
}
