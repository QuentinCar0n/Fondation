import Foundation
import Testing
@testable import FondationKit

/// `destination` of a scheduled task's options (`schedule.<id>.options`): a bot inbox instead
/// of a thread, same JSON as the daemon's `ScheduleDestination`.
struct ScheduleDestinationTests {
    @Test func decodesBotDestination() throws {
        let d = try JSONDecoder().decode(ScheduleDestinationDTO.self, from: Data(#"{"kind":"bot","botId":"bot_1"}"#.utf8))
        #expect(d == ScheduleDestinationDTO(kind: "bot", botId: "bot_1"))
    }

    @Test func encodesTheDaemonShape() throws {
        let data = try JSONEncoder().encode(ScheduleDestinationDTO.bot("bot_2"))
        let v = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(v == ["kind": "bot", "botId": "bot_2"])
        #expect(ScheduleDestinationDTO.bot("bot_2").isBot)
        #expect(!ScheduleDestinationDTO(kind: "thread", botId: nil).isBot)
    }
}
