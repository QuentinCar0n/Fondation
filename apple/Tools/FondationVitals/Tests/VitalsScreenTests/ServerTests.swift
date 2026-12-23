import Foundation
import Testing
@testable import VitalsScreen

struct ServerTests {
    private let server = Server { .object(["type": .string("text")]) }

    private func reply(_ line: String) throws -> [String: Any] {
        let text = try #require(server.answer(line).reply)
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func answersTheHost() throws {
        let i = try reply(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        #expect(i["id"] as? Int == 1 && i["result"] is [String: Any])
        let r = try reply(#"{"jsonrpc":"2.0","id":2,"method":"ui.render","params":{"contribution_id":"vitals"}}"#)
        #expect((r["result"] as? [String: Any])?["type"] as? String == "text")
        for m in ["state", "event"] {
            let s = try reply(#"{"jsonrpc":"2.0","id":3,"method":"\#(m)"}"#)
            #expect(s["result"] is NSNull && s["error"] == nil)
        }
    }

    /// The host reads the id as an unsigned integer: "1.0" would never match.
    @Test func idStaysAnInteger() {
        #expect(server.answer(#"{"id":7,"method":"state"}"#).reply?.contains(#""id":7,"#) == true)
        #expect(server.answer(#"{"id":"e1","method":"state"}"#).reply?.contains(#""id":"e1""#) == true)
    }

    @Test func unknownMethodIsAnErrorNotAnEnd() throws {
        let r = try reply(#"{"id":4,"method":"action.invoke"}"#)
        #expect((r["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect(!server.answer(#"{"id":4,"method":"nope"}"#).stop)
    }

    @Test func shutdownAnswersThenEnds() {
        let (reply, stop) = server.answer(#"{"id":5,"method":"shutdown"}"#)
        #expect(reply != nil && stop)
        #expect(server.answer(#"{"method":"shutdown"}"#) == (nil, true))
    }

    @Test func noiseIsIgnored() {
        for line in ["", "hello", "[1]", "{}", #"{"id":1,"result":3}"#] {
            #expect(server.answer(line) == (nil, false))
        }
    }
}
