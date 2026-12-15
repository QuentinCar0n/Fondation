import Foundation

// Local Live Activity of a running turn (T3: "Send activity to mobile notifications and Live
// Activities"). T3 drives it by push through T3 Connect. Fondation starts and updates it on the
// iPhone itself while the app receives the activity over the tunnel or the LAN direct path:
// no APNs key, no relay. Shared by the app (start, update, end) and the widget extension (UI).

/// Text of one turn state, the same on the Lock Screen and in the Dynamic Island.
public enum FondationTurnText {
    public static func headline(_ phase: String) -> String {
        switch phase {
        case "starting": "Setting up"
        case "awaiting_input", "awaiting_approval": "Needs your answer"
        case "completed", "idle", "settled": "Finished"
        case "failed", "error", "errored": "Failed"
        default: "Working"
        }
    }

    public static func isFinal(_ phase: String) -> Bool {
        ["completed", "idle", "settled", "failed", "error", "errored"].contains(phase)
    }

    public static func symbol(_ phase: String) -> String {
        switch phase {
        case "awaiting_input", "awaiting_approval": "questionmark.bubble"
        case "completed", "idle", "settled": "checkmark.circle"
        case "failed", "error", "errored": "exclamationmark.triangle"
        default: "circle.dotted"
        }
    }
}

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

public struct FondationTurnAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// RunStateDTO.kind: starting | running | awaiting_input | completed | failed ...
        public var phase: String
        public var startedAt: Date
        public var updatedAt: Date

        public init(phase: String, startedAt: Date, updatedAt: Date = .now) {
            self.phase = phase
            self.startedAt = startedAt
            self.updatedAt = updatedAt
        }
    }

    public var threadID: String
    public var threadTitle: String
    public var environment: String

    public init(threadID: String, threadTitle: String, environment: String) {
        self.threadID = threadID
        self.threadTitle = threadTitle
        self.environment = environment
    }
}
#endif
