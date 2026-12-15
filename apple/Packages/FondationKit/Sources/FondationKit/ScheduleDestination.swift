import Foundation

/// `destination` of a scheduled task's options (KV `schedule.<id>.options`), same JSON as the
/// daemon's `ScheduleDestination`: `{"kind":"bot","botId":"..."}` sends each run to the bot's
/// inbox instead of a thread (SPEC bots section 6). Absent: the thread settings apply.
public struct ScheduleDestinationDTO: Codable, Equatable, Sendable {
    public var kind: String
    public var botId: String?

    public init(kind: String, botId: String?) {
        self.kind = kind
        self.botId = botId
    }

    /// Destination value of the bot entry in the editors' destination list.
    public static let botKind = "bot"

    public static func bot(_ id: String?) -> ScheduleDestinationDTO {
        ScheduleDestinationDTO(kind: botKind, botId: id)
    }

    public var isBot: Bool { kind == Self.botKind }
}
