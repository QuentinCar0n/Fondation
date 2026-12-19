import Foundation
import Testing
@testable import FondationKit

/// Mux v2 bookkeeping, mirrored by `crates/fondation-remote/src/cloud_relay/resume_tests.rs`.
@Suite struct RelayMuxTests {
    func reply(_ session: String, resumed: Bool, rx: UInt64) -> [String: Any] {
        ["status": "ok", "mux": 2, "session": session, "resumed": resumed, "rx": NSNumber(value: rx)]
    }

    @Test func framesAreBufferedUntilAckedAndResentAfterTheHostCount() {
        var m = RelayMuxState()
        #expect(m.hello["mux"] as? Int == 2)
        #expect(m.hello["resume"] == nil)
        _ = m.accept(reply: reply("s1", resumed: false, rx: 0))
        #expect(m.resumable)
        for i in 0..<10 { _ = m.outgoing(RelayMuxState.frameData, 1, Data([UInt8(i)])) }
        #expect(m.unackedFrames == 10)
        // The host acknowledges 4 frames.
        var ack = RelayMuxState.frame(RelayMuxState.frameAck, 0, withUnsafeBytes(of: UInt64(4).bigEndian) { Data($0) })
        #expect(m.incoming(ack) == .ack)
        #expect(m.unackedFrames == 6)
        // Link lost; the new handshake says the host got 7 frames: 8, 9, 10 go out again.
        #expect(m.hello["resume"] as? String == "s1")
        let (resumed, again) = m.accept(reply: reply("s1", resumed: true, rx: 7))
        #expect(resumed)
        #expect(again.count == 3)
        #expect(again.first?.last == 7)
        ack = RelayMuxState.frame(RelayMuxState.frameAck, 0, withUnsafeBytes(of: UInt64(10).bigEndian) { Data($0) })
        _ = m.incoming(ack)
        #expect(m.unackedFrames == 0)
        #expect(m.unackedBytes == 0)
    }

    @Test func receivedFramesAreCountedAndAcked() {
        var m = RelayMuxState()
        _ = m.accept(reply: reply("s", resumed: false, rx: 0))
        let f = RelayMuxState.frame(RelayMuxState.frameData, 3, Data("hi".utf8))
        #expect(m.incoming(f) == .frame(kind: RelayMuxState.frameData, stream: 3, body: Data("hi".utf8)))
        _ = m.incoming(f)
        #expect(m.rxCount == 2)
        #expect(m.hello["rx"] as? UInt64 == 2)
        let a = m.ackFrame()
        #expect(a.count == 13 && a[0] == RelayMuxState.frameAck && a.last == 2)
        #expect(m.sinceAck == 0)
    }

    @Test func aForgottenSessionStartsOverAndAnOldDaemonMeansV1() {
        var m = RelayMuxState()
        _ = m.accept(reply: reply("a", resumed: false, rx: 0))
        _ = m.outgoing(RelayMuxState.frameOpen, 1)
        // Daemon restarted: new id, not resumed.
        let (resumed, again) = m.accept(reply: reply("b", resumed: false, rx: 0))
        #expect(!resumed && again.isEmpty && m.txSeq == 0)
        // Daemon without mux v2.
        let (r2, _) = m.accept(reply: ["status": "ok"])
        #expect(!r2 && !m.resumable && m.sessionID == nil)
        _ = m.outgoing(RelayMuxState.frameData, 1, Data([1]))
        #expect(m.unackedFrames == 0, "v1 buffers nothing")
    }

    @Test func windowPausesReaders() {
        var m = RelayMuxState()
        _ = m.accept(reply: reply("w", resumed: false, rx: 0))
        let chunk = Data(count: 16 * 1024)
        var n = 0
        while !m.overWindow { _ = m.outgoing(RelayMuxState.frameData, 1, chunk); n += 1 }
        #expect(n == RelayMuxState.maxUnackedBytes / (16 * 1024 + 5) + 1)
    }
}
