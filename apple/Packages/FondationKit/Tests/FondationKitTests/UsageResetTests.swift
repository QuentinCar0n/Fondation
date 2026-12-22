import Foundation
import SwiftUI
import Testing
@testable import FondationKit

@MainActor
struct UsageResetTests {
    private func credits(_ json: String) throws -> UsageResetCredits {
        try JSONDecoder().decode(UsageResetCredits.self, from: Data(json.utf8))
    }

    @Test func noButtonWithoutAnOffer() throws {
        #expect(try credits(#"{"available_count":0,"next_expires_at_ms":null,"restores_percent":null}"#).choices.isEmpty)
    }

    @Test func codexHasOneChoiceWithoutAnId() throws {
        let c = try credits(#"{"available_count":2,"next_expires_at_ms":90000000}"#).choices
        #expect(c.map(\.creditId) == [nil])
        #expect(c[0].kind == .usage)
        #expect(c[0].summary(nowMs: 0) == "2 resets · expires in 1d 1h")
        #expect(c[0].summary(nowMs: 90_000_001) == "2 resets", "an expiry in the past is not shown")
    }

    @Test func claudeHasOneChoicePerKind() throws {
        let c = try credits(#"""
        {"available_count":3,"options":[
          {"id":"s","kind":"session","available_count":1,"expires_at_ms":null},
          {"id":"w","kind":"weekly","available_count":2},
          {"id":"n","kind":"a_new_kind","available_count":1},
          {"id":"gone","kind":"full","available_count":0}]}
        """#).choices
        #expect(c.map(\.id) == ["s", "w", "n"])
        #expect(c.map(\.kind) == [.session, .weekly, .usage])
        #expect(c[0].summary(nowMs: 0) == "1 reset")
    }

    @Test func theBarStartsFromTheLimitsItRefills() {
        func level(_ k: UsageResetChoice.Kind, _ remaining: [String: Int]) -> Double {
            UsageResetChoice(creditId: nil, kind: k, count: 1, expiresAtMs: nil).level(remaining: remaining)
        }
        let r = ["five_hour": 0, "seven_day": 40, "seven_day_fable": 25, "monthly_spend": 0]
        #expect(level(.session, r) == 0)
        #expect(level(.weekly, r) == 0.4)
        #expect(level(.fable, r) == 0.25)
        #expect(level(.usage, ["primary": 60, "secondary": 12]) == 0.12)
        #expect(level(.full, ["seven_day": 30, "monthly_spend": 0]) == 0.3)
        #expect(level(.usage, [:]) == 0)
    }

    private func answer(_ status: Int, _ body: String) -> UsageResetAnswer {
        .parse(status: status, data: Data(body.utf8))
    }

    @Test func onlyAClearAnswerIsASuccess() {
        let ok = answer(200, #"{"outcome":"reset","message":"x","settled":true}"#)
        #expect(ok.refilled && ok.settled)
        #expect(answer(200, #"{"outcome":"already_redeemed","message":"x","settled":true}"#).refilled)
        #expect(!answer(200, #"{"outcome":"nothing_to_reset","message":"x","settled":true}"#).refilled)
        for unclear in [answer(200, "OK"), answer(200, #"{"outcome":"later","message":"x","settled":true}"#),
                        answer(502, "<html>Bad gateway</html>"), answer(0, "")] {
            #expect(unclear == .unconfirmed)
            #expect(!unclear.settled && !unclear.refilled)
        }
        let refused = answer(422, #"{"outcome":"failed","message":"Sign in to Codex to use a reset.","settled":true}"#)
        #expect(refused.message == "Sign in to Codex to use a reset.")
        #expect(refused.settled && !refused.refilled)
        #expect(answer(403, "This connection cannot manage provider accounts.").message == "This connection cannot manage provider accounts.")
        #expect(answer(501, "Not yet.").settled, "a daemon from before resets worked")
        #expect(answer(404, "<html></html>").message == "Couldn't use the reset.")
    }

    /// The same attempt until its outcome is known, then a new one.
    @Test func anOpenAttemptKeepsItsId() {
        let key = "test|\(UUID().uuidString)"
        let first = UsageResetClient.attempt(for: key)
        #expect(UsageResetClient.attempt(for: key) == first)
        #expect(UsageResetClient.attempt(for: key + "|other") != first)
        UsageResetClient.close(key)
        #expect(UsageResetClient.attempt(for: key) != first)
        // What the daemon accepts as an id (`valid_id`).
        #expect(first.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil)
    }

    /// Captures of every state, when FONDATION_RENDER_DIR is set.
    @Test func renderStates() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        let base = URL(string: "http://127.0.0.1:1")!
        for scheme in [ColorScheme.dark, .light] {
            let states: [(UsageResetButton.Phase, Double)] = [(.idle, 0), (.idle, 0.35), (.working, 0.1), (.done, 0)]
            let view = VStack(alignment: .leading, spacing: 18) {
                UsageResetCard(choice: .init(creditId: "s", kind: .session, count: 1, expiresAtMs: Int64(Date().timeIntervalSince1970 * 1000) + 190_000_000),
                               account: "Work", accountKey: "a", base: base, level: 0.04, accent: FStyle.claude, canManage: true) {}
                UsageResetCard(choice: .init(creditId: nil, kind: .usage, count: 2, expiresAtMs: nil),
                               account: nil, accountKey: "b", base: base, level: 0.46, accent: FStyle.hex(0x8B8B8B), canManage: true) {}
                HStack(spacing: 12) {
                    ForEach(states.indices, id: \.self) { i in
                        UsageResetButton(phase: states[i].0, level: states[i].1, accent: FStyle.claude) {}.frame(width: 172)
                    }
                }
            }
            .padding(24).frame(width: 800, alignment: .leading)
            .background(FStyle.canvas(scheme))
            .environment(\.colorScheme, scheme)
            let r = ImageRenderer(content: view)
            r.scale = 2
            let image = try #require(r.nsImage)
            let rep = try #require(NSBitmapImageRep(data: image.tiffRepresentation ?? Data()))
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("usage-reset-\(scheme == .dark ? "dark" : "light").png"))
        }
    }
}
