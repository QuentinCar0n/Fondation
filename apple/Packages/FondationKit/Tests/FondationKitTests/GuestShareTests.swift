import Foundation
import Testing
@testable import FondationKit

struct GuestShareTests {
    private let json = """
    {"id":"gs0123456789abcdef","thread_id":"t1","created_at_ms":1000,"expires_at_ms":%EXP%,
     "guest_name":"Ada","messages":[
       {"id":"gm1","text":"Run the tests","status":"pending","created_at_ms":2000,
        "attachments":[{"hash_blake3":"abc","filename":"log.txt","mime":"text/plain","size_bytes":5}]},
       {"id":"gm2","text":"old","status":"sent","created_at_ms":1500}]}
    """

    private func share(expiresIn seconds: Double, now: Date) throws -> GuestShareState {
        let exp = Int64((now.timeIntervalSince1970 + seconds) * 1000)
        let data = Data(json.replacingOccurrences(of: "%EXP%", with: String(exp)).utf8)
        return try JSONDecoder().decode(GuestShareState.self, from: data)
    }

    @Test func decodesTheDaemonShareAndItsWaitingMessages() throws {
        let now = Date()
        let s = try share(expiresIn: 3600 * 5 + 30, now: now)
        #expect(s.guestName == "Ada")
        #expect(s.pending.map(\.id) == ["gm1"])
        #expect(s.pending.first?.attachments.first?.filename == "log.txt")
        #expect(s.messages.last?.attachments.isEmpty == true)
        #expect(s.statusLabel(now: now) == "Ada is a guest")
    }

    @Test func formatsTimeLeftLikeT3() throws {
        let now = Date()
        #expect(try share(expiresIn: 5 * 3600 + 59 * 60, now: now).timeLeft(now: now) == "5h left")
        #expect(try share(expiresIn: 59 * 60 + 10, now: now).timeLeft(now: now) == "59m left")
        #expect(try share(expiresIn: 10, now: now).timeLeft(now: now) == "1m left")
        let gone = try share(expiresIn: -1, now: now)
        #expect(gone.timeLeft(now: now) == "Expired")
        #expect(gone.statusLabel(now: now) == "Guest link expired")
    }
}
