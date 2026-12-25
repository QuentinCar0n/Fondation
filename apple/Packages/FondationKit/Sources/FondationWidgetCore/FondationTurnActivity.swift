import Foundation

// Local Live Activity of a running turn. Fondation starts and updates it on the
// iPhone itself while the app receives the activity over the tunnel or the LAN direct path:
// no APNs key, no relay. Shared by the app (start, update, end) and the widget extension (UI).

/// Text of one turn state, the same on the Lock Screen and in the Dynamic Island.
public enum FondationTurnText {
    /// FStatus word of the phase: Working, Needs you, Done, Failed or Stopped.
    public static func headline(_ phase: String) -> String { FStatus(turnPhase: phase).label }

    public static func isFinal(_ phase: String) -> Bool {
        ["completed", "idle", "settled", "failed", "error", "errored"].contains(phase)
    }

    public static func symbol(_ phase: String) -> String { FStatus(turnPhase: phase).symbol }
}

/// Buttons of the turn Live Activity (Stop, Allow, Not now). Wired by the app in its `init`,
/// before any intent runs; nil in the widget extension. Each throws when the Mac was not reached.
public enum FondationTurnBridge {
    /// Stops the turn of a thread.
    @MainActor public static var stop: ((_ threadId: String) async throws -> Void)?
    /// Answers one approval request: allow (once) or not now (decline).
    @MainActor public static var respond: ((_ threadId: String, _ requestId: String, _ allow: Bool) async throws -> Void)?
}

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

public struct FondationTurnAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// RunStateDTO.kind: starting | running | awaiting_input | completed | failed ...
        public var phase: String
        public var startedAt: Date
        public var updatedAt: Date
        /// Current step ("Running swift test"), nil when unknown. Optional: pushes from the
        /// machine (mobile_push.rs) carry only the three fields above.
        public var step: String?
        /// Open approval this activity can answer (Allow / Not now), bound to that request only.
        public var requestId: String?
        /// What the approval is for ("git push origin main").
        public var target: String?
        /// `target` is the whole request: the activity offers Allow. Else it offers Open.
        public var isWhole: Bool?

        public init(phase: String, startedAt: Date, updatedAt: Date = .now, step: String? = nil,
                    requestId: String? = nil, target: String? = nil, isWhole: Bool? = nil) {
            self.phase = phase
            self.startedAt = startedAt
            self.updatedAt = updatedAt
            self.step = step
            self.requestId = requestId
            self.target = target
            self.isWhole = isWhole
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
