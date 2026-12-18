import Foundation
import Testing
@testable import FondationKit

/// [BOT-8, BOT-10] The channel guide checks itself from the daemon's view; New bot sheet texts.
@MainActor
struct BotChannelGuideTests {
    static func status(_ health: String, code: String? = nil, error: String? = nil, ignored: Int = 0,
                       lastMessage: Int64? = nil) -> BotChannelStatusDTO {
        BotChannelStatusDTO(health: health, lastError: error, lastErrorCode: code, ignoredUnknown: ignored, lastMessageMs: lastMessage)
    }

    @Test func telegramGuideStartsUnchecked() {
        let steps = BotChannelGuide.telegram(nil)
        #expect(steps.map(\.number) == [1, 2, 3])
        #expect(steps.allSatisfy { $0.state == .todo })
        #expect(steps[0].link == BotChannelGuide.botFatherURL)
    }

    @Test func telegramGuideChecksTokenThenPerson() {
        let t = TelegramChannelDTO(enabled: true, hasToken: true, botUsername: "ops_bot", allowedUserIds: [42],
                                   status: Self.status("connected"),
                                   recentUnknown: [UnknownSenderDTO(id: "42", name: "Quentin"), UnknownSenderDTO(id: "7", name: "Eve")])
        let steps = BotChannelGuide.telegram(t)
        #expect(steps.map(\.state) == [.done, .done, .done])
        #expect(steps[1].detail == "@ops_bot")
        #expect(steps[2].detail == "Quentin")
        #expect(steps[2].link == URL(string: "https://t.me/ops_bot"))
        #expect(BotChannelGuide.telegramPeople(t) == [BotChannelPerson(id: "42", name: "Quentin", subtitle: "42")])
        #expect(BotChannelGuide.telegramWaiting(t).map(\.id) == ["7"])
    }

    @Test func telegramWaitingSenderNeedsYou() {
        let t = TelegramChannelDTO(enabled: false, hasToken: true, status: Self.status("disabled"),
                                   recentUnknown: [UnknownSenderDTO(id: "7", name: "Eve")])
        let step = BotChannelGuide.telegram(t)[2]
        #expect(step.state == .needsAction)
        #expect(step.detail == "1 person wrote: allow below")
    }

    @Test func refusedTokenNeedsYou() {
        let t = TelegramChannelDTO(enabled: true, hasToken: true, status: Self.status("error", code: "token_refused", error: "Unauthorized"))
        #expect(BotChannelGuide.telegram(t)[1].state == .needsAction)
        #expect(BotChannelGuide.header(t.status, enabled: true) == ("Stopped", .error))
    }

    @Test func unnamedPersonShowsTheIdOnce() {
        let t = TelegramChannelDTO(enabled: true, hasToken: true, allowedUserIds: [99], status: Self.status("connected"))
        #expect(BotChannelGuide.telegramPeople(t) == [BotChannelPerson(id: "99", name: "99", subtitle: nil)])
    }

    @Test func imessagePrerequisitesFollowStatusCodes() {
        let off = BotChannelGuide.imessage(nil)
        #expect(off.map(\.state) == [.todo, .todo, .todo, .todo])

        let fda = IMessageChannelDTO(enabled: true, allowedHandles: ["+33600000000"],
                                     status: Self.status("error", code: "full_disk_access", error: "No access"))
        let steps = BotChannelGuide.imessage(fda)
        #expect(steps[1].state == .needsAction)
        #expect(steps[3].state == .done)
        #expect(steps[3].detail == "+33600000000")

        let running = IMessageChannelDTO(enabled: true, allowedHandles: ["a@b.c"], status: Self.status("connected"))
        #expect(BotChannelGuide.imessage(running).map(\.state) == [.done, .done, .todo, .done])
        let replied = IMessageChannelDTO(enabled: true, allowedHandles: ["a@b.c"], status: Self.status("connected", lastMessage: 5))
        #expect(BotChannelGuide.imessage(replied).map(\.state) == [.done, .done, .done, .done])
        let automation = IMessageChannelDTO(enabled: true, allowedHandles: ["a@b.c"],
                                            status: Self.status("connected", code: "automation_messages", error: "x", lastMessage: 5))
        #expect(BotChannelGuide.imessage(automation)[2].state == .needsAction)
    }

    @Test func headerAndIgnoredCount() {
        #expect(BotChannelGuide.header(nil, enabled: false) == ("Not set up", .off))
        #expect(BotChannelGuide.header(Self.status("connected"), enabled: true) == ("Connected", .connected))
        #expect(BotChannelGuide.header(Self.status("connecting"), enabled: true) == ("Connecting…", .pending))
        #expect(BotChannelGuide.header(Self.status("connected"), enabled: false) == ("Off", .off))
        #expect(BotChannelGuide.ignoredText(Self.status("connected", ignored: 3)) == "3 messages from unknown senders")
        #expect(BotChannelGuide.ignoredText(Self.status("connected", ignored: 1)) == "1 message from an unknown sender")
        #expect(BotChannelGuide.ignoredText(Self.status("connected")) == nil)
    }

    @Test func creationTexts() throws {
        #expect(BotCreationText.createTitle(name: " Ops ") == "Create Ops")
        #expect(BotCreationText.createTitle(name: "") == "Create bot")
        for t in BotTemplate.allCases {
            #expect(!BotCreationText.sentence(t).contains("com."))
        }
        let claude = ProviderInstanceStatus(instanceId: "claude", label: "Claude", driverKind: "claude", available: true,
                                            version: nil, defaultModel: nil, models: [])
        #expect(BotCreationText.engineSummary(.provider("claude", model: "opus"), providers: [claude]) == "Claude · opus")
        #expect(BotCreationText.engineSummary(.native(vendor: "xai", model: "grok", secretId: "K"), providers: []) == "xAI · grok")
        #expect(BotCreationText.engineSummary(BotEngineDTO(kind: ""), providers: []) == nil)

        let bot = try JSONDecoder().decode(Bot.self, from: Data(BotModelsTests.botJSON.utf8))
        #expect(BotCreationText.appsPatch(for: bot, wanted: ["com.apple.Safari"]) == nil)
        let body = try #require(BotCreationText.appsPatch(for: bot, wanted: ["com.apple.Notes"]))
        let policy = try #require(body["policy"] as? [String: Any])
        #expect(policy["allowedApps"] as? [String] == ["com.apple.Notes"])
        #expect(policy["allowedFolders"] as? [String] == ["/tmp"])
    }
}
