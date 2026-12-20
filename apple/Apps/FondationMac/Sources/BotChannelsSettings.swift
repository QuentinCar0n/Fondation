import AppKit
import FondationKit
import SwiftUI

/// Channels of a bot (Telegram, iMessage) in its Settings tab and in the New bot sheet, one card
/// per channel with a guide that checks itself ([BOT-10], `BotChannelGuide`). Every change is sent at once
/// (`FondationAPI+BotChannels.swift`); the view is read again every 5 s while the section is on
/// screen. A refusal shows under the field that was acted on, a missing API token at the top.
/// The Telegram token lives only in its `SecureField` until it is sent: never logged, never
/// shown back (a stored token shows "Token saved").
struct BotChannelsSettings: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.botQuietFooters) private var quiet

    @State private var channels: BotChannelsDTO?
    @State private var loadError: BotChannelError?
    /// Bumped by every write: a read that started before it is not applied over its answer.
    @State private var writes = 0
    @State private var busy = false
    /// Reads that failed in a row since the last one that worked.
    @State private var failedReads = 0

    @State private var token = ""
    @State private var newUserId = ""
    @State private var newHandle = ""
    @State private var errors: [Field: BotChannelError] = [:]
    @State private var localIdProblem: String?
    /// The token field shows again under a saved token after "Replace".
    @State private var replacingToken = false

    /// Where a refusal is shown: the field or control the user acted on.
    enum Field: Hashable {
        case telegramSwitch, telegramToken, telegramIds, telegramTest
        case imessageSwitch, imessageHandles, imessageTest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let loadError, loadError.needsLocalToken || channels == nil {
                SSection(quiet ? "" : "Channels") { SBlock { errorText(loadError.message) } }
            } else if channels == nil {
                SSection(quiet ? "" : "Channels") { SBlock { ProgressView().controlSize(.small) } }
            }
            if channels != nil, failedReads >= 2, loadError?.needsLocalToken != true {
                errorText("Could not refresh. The settings below may be out of date.")
                    .padding(.horizontal, FMetrics.hPadding).padding(.bottom, 10)
            }
            if channels != nil {
                telegramCard
                imessageCard
            }
        }
        // Tied to the view: runs while the section is on screen, cancelled when it goes.
        .task(id: botId) {
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Telegram

    private var telegram: TelegramChannelDTO? { channels?.telegram }

    /// [BOT-10] One card: status and switch in the header, a numbered guide that checks itself,
    /// the test, then the people allowed and what was ignored.
    @ViewBuilder
    private var telegramCard: some View {
        let t = telegram
        let steps = BotChannelGuide.telegram(t)
        SSection("Telegram", subtitle: quiet ? "" : "Talk to this bot from Telegram. Only the people you allow reach it.") {
            HStack(spacing: 10) {
                BotChannelStatusBadge(t?.status, enabled: t?.enabled ?? false)
                SSwitch(isOn: Binding(get: { t?.enabled ?? false }, set: { setTelegram($0) }), label: "Use Telegram")
                    .disabled(busy)
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                fieldErrorText(.telegramSwitch)
                ForEach(steps) { step in
                    VStack(alignment: .leading, spacing: 8) {
                        BotChannelStepRow(step) { telegramAccessory(step) }
                        telegramStepBody(step, t)
                    }
                }
                statusLine(t?.status, enabled: t?.enabled ?? false)
            }
            .padding(.horizontal, FMetrics.hPadding).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            testRow(kind: "telegram", test: .telegramTest, canTest: (t?.enabled ?? false) && !(t?.allowedUserIds ?? []).isEmpty)
            SStackRow("Allowed people", "Only their messages reach this bot.") {
                let people = BotChannelGuide.telegramPeople(t)
                if people.isEmpty {
                    Text("No one yet").font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                } else {
                    ForEach(people) { person in
                        personRow(person) { if let id = Int64(person.id) { removeUserId(id) } }
                    }
                }
                HStack(spacing: 7) {
                    STextField(placeholder: "Telegram user id, like 123456789", text: $newUserId, width: nil, height: 28) { addTypedUserId() }
                        .accessibilityLabel("Telegram user id to allow")
                    SSmallButton("Add", icon: "plus") { addTypedUserId() }
                        .disabled(blank(newUserId) || busy)
                        .accessibilityLabel("Add user id")
                }
                if let localIdProblem { errorText(localIdProblem) }
                fieldErrorText(.telegramIds)
            }
            if let ignored = BotChannelGuide.ignoredText(t?.status) {
                SRow("Ignored", ignored) { EmptyView() }
            }
        }
    }

    @ViewBuilder
    private func telegramAccessory(_ step: BotChannelGuideStep) -> some View {
        switch step.kind {
        case .createBot where step.state != .done:
            SSmallButton("Open @BotFather", icon: "arrow.up.right") { NSWorkspace.shared.open(BotChannelGuide.botFatherURL) }
                .help("Opens BotFather in Telegram: send /newbot and follow its questions")
        case .pasteToken where telegram?.hasToken == true && !replacingToken:
            SSmallButton("Replace") { replacingToken = true }
                .accessibilityLabel("Replace the bot token")
        case .allowYourself where step.link != nil && step.state != .done:
            SSmallButton("Open chat", icon: "arrow.up.right") { if let url = step.link { NSWorkspace.shared.open(url) } }
                .help("Opens your bot in Telegram: send it any message")
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func telegramStepBody(_ step: BotChannelGuideStep, _ t: TelegramChannelDTO?) -> some View {
        switch step.kind {
        case .pasteToken where t?.hasToken != true || replacingToken || step.state == .needsAction:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    SecureField("", text: $token, prompt: Text("Paste the token from @BotFather"))
                        .textFieldStyle(.plain).font(SFont.ui(13))
                        .padding(.horizontal, 8).frame(height: 28).frame(maxWidth: .infinity).sField()
                        .accessibilityLabel("Telegram bot token")
                        .onSubmit(saveToken)
                    SSmallButton("Save token", prominent: !blank(token)) { saveToken() }
                        .disabled(blank(token) || busy)
                }
                Text("Kept in the daemon's vault on this Mac, never shown again.")
                    .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                fieldErrorText(.telegramToken)
            }
            .padding(.leading, 30)
        case .allowYourself:
            let waiting = BotChannelGuide.telegramWaiting(t)
            if !waiting.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(waiting) { sender in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: sender.name).font(.system(size: 13)).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                                Text(verbatim: sender.id).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
                            }
                            Spacer()
                            if let uid = sender.userId {
                                SSmallButton("Allow", icon: "plus", prominent: true) { addUserId(uid) }
                                    .disabled(busy)
                                    .accessibilityLabel("Allow \(sender.name)")
                            }
                        }
                    }
                }
                .padding(.leading, 30)
            }
        default:
            EmptyView()
        }
    }

    private func setTelegram(_ on: Bool) {
        if on {
            let typed = token
            let ids = telegram?.allowedUserIds ?? []
            write(.telegramSwitch, tokenSent: !blank(typed)) {
                await store.saveTelegramChannel(botId: botId, enabled: true, token: typed, allowedUserIds: ids)
            }
        } else {
            write(.telegramSwitch, tokenSent: false) {
                await store.disableBotChannel(botId: botId, kind: "telegram")
            }
        }
    }

    /// A blank field is never sent: the stored token stays.
    private func saveToken() {
        guard !blank(token), !busy else { return }
        let typed = token
        let enabled = telegram?.enabled ?? false
        let ids = telegram?.allowedUserIds ?? []
        write(.telegramToken, tokenSent: true) {
            await store.saveTelegramChannel(botId: botId, enabled: enabled, token: typed, allowedUserIds: ids)
        }
    }

    /// The typed id stays in the field until the daemon saves it: a refusal keeps it to fix.
    private func addTypedUserId() {
        let raw = newUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !busy else { return }
        guard raw.allSatisfy({ $0.isASCII && $0.isNumber }), let id = Int64(raw), id > 0 else {
            localIdProblem = "Enter a Telegram user id: digits only."
            return
        }
        localIdProblem = nil
        addUserId(id) { newUserId = "" }
    }

    private func addUserId(_ id: Int64, onSaved: @escaping () -> Void = {}) {
        var ids = telegram?.allowedUserIds ?? []
        guard !ids.contains(id) else { onSaved(); return }
        ids.append(id)
        saveUserIds(ids, onSaved: onSaved)
    }

    private func removeUserId(_ id: Int64) {
        saveUserIds((telegram?.allowedUserIds ?? []).filter { $0 != id })
    }

    /// The list alone: the token field is not sent with it.
    private func saveUserIds(_ ids: [Int64], onSaved: @escaping () -> Void = {}) {
        let enabled = telegram?.enabled ?? false
        write(.telegramIds, tokenSent: false, onSaved: onSaved) {
            await store.saveTelegramChannel(botId: botId, enabled: enabled, token: nil, allowedUserIds: ids)
        }
    }

    // MARK: iMessage

    private var imessage: IMessageChannelDTO? { channels?.imessage }

    /// [BOT-10] Same card as Telegram: the prerequisites on this Mac as guide lines, each with its
    /// check or an "Open Settings" button, then the people allowed.
    @ViewBuilder
    private var imessageCard: some View {
        let m = imessage
        SSection("iMessage", subtitle: quiet ? "" : "Uses the Apple ID signed in to Messages on this Mac. Use a separate Apple ID for bots.") {
            HStack(spacing: 10) {
                BotChannelStatusBadge(m?.status, enabled: m?.enabled ?? false)
                SSwitch(isOn: Binding(get: { m?.enabled ?? false }, set: { setIMessage($0) }), label: "Use iMessage")
                    .disabled(busy)
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                fieldErrorText(.imessageSwitch)
                ForEach(BotChannelGuide.imessage(m)) { step in
                    BotChannelStepRow(step) { imessageAccessory(step) }
                }
                statusLine(m?.status, enabled: m?.enabled ?? false)
            }
            .padding(.horizontal, FMetrics.hPadding).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            testRow(kind: "imessage", test: .imessageTest, canTest: (m?.enabled ?? false) && !(m?.allowedHandles ?? []).isEmpty)
            SStackRow("Allowed people", "Every message from these senders goes to this bot.") {
                let people = BotChannelGuide.imessagePeople(m)
                if people.isEmpty {
                    Text("No one yet").font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                } else {
                    ForEach(people) { person in personRow(person) { removeHandle(person.id) } }
                }
                HStack(spacing: 7) {
                    STextField(placeholder: "+33612345678 or name@icloud.com", text: $newHandle, width: nil, height: 28) { addHandle() }
                        .accessibilityLabel("Phone number or email to allow")
                    SSmallButton("Add", icon: "plus") { addHandle() }
                        .disabled(blank(newHandle) || busy)
                        .accessibilityLabel("Add sender")
                }
                fieldErrorText(.imessageHandles)
            }
            if let ignored = BotChannelGuide.ignoredText(m?.status) {
                SRow("Ignored", ignored) { EmptyView() }
            }
        }
    }

    /// Decided on the daemon's codes (through the guide), never on the text.
    @ViewBuilder
    private func imessageAccessory(_ step: BotChannelGuideStep) -> some View {
        switch step.kind {
        case .fullDiskAccess where step.state != .done:
            SSmallButton("Open Settings", icon: "gearshape") { NSWorkspace.shared.open(BotChannelGuide.fullDiskAccessURL) }
                .help("Open Full Disk Access in System Settings, then turn on FondationComputerHelper")
                .accessibilityLabel("Open Full Disk Access settings")
        case .automation where step.state == .needsAction:
            SSmallButton("Open Settings", icon: "gearshape") { NSWorkspace.shared.open(BotChannelGuide.automationURL) }
                .help("Open Automation in System Settings, then allow Fondation to control Messages")
                .accessibilityLabel("Open Automation settings")
        default:
            EmptyView()
        }
    }

    private func setIMessage(_ on: Bool) {
        if on {
            let handles = imessage?.allowedHandles ?? []
            write(.imessageSwitch, tokenSent: false) {
                await store.saveIMessageChannel(botId: botId, enabled: true, allowedHandles: handles)
            }
        } else {
            write(.imessageSwitch, tokenSent: false) {
                await store.disableBotChannel(botId: botId, kind: "imessage")
            }
        }
    }

    /// The typed handle stays in the field until the daemon saves it: a refusal keeps it to fix.
    private func addHandle() {
        let handle = newHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !handle.isEmpty, !busy else { return }
        var handles = imessage?.allowedHandles ?? []
        guard !handles.contains(handle) else { newHandle = ""; return }
        handles.append(handle)
        saveHandles(handles) { newHandle = "" }
    }

    private func removeHandle(_ handle: String) {
        saveHandles((imessage?.allowedHandles ?? []).filter { $0 != handle })
    }

    private func saveHandles(_ handles: [String], onSaved: @escaping () -> Void = {}) {
        let enabled = imessage?.enabled ?? false
        write(.imessageHandles, tokenSent: false, onSaved: onSaved) {
            await store.saveIMessageChannel(botId: botId, enabled: enabled, allowedHandles: handles)
        }
    }

    // MARK: Status

    /// The daemon's full error under the guide, only when there is one.
    @ViewBuilder
    private func statusLine(_ status: BotChannelStatusDTO?, enabled: Bool) -> some View {
        if let status {
            let health = BotChannelHealth.label(status, enabled: enabled)
            if health.isError {
                Text(verbatim: health.text).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func testRow(kind: String, test: Field, canTest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SSmallButton("Send test message", icon: "paperplane", prominent: canTest) { sendTest(kind: kind, field: test) }
                    .disabled(!canTest || busy)
                    .help(canTest ? "Sends a short message to the first allowed person" : "Turn the channel on and allow someone first")
                if !canTest {
                    Text("Turn it on and allow someone first.").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                }
                Spacer()
            }
            fieldErrorText(test)
        }
        .padding(.horizontal, FMetrics.hPadding).padding(.vertical, 10)
    }

    /// A person: the name first, the raw id under it, and a remove button.
    private func personRow(_ person: BotChannelPerson, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: person.name).font(.system(size: 13)).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                if let sub = person.subtitle {
                    Text(verbatim: sub).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
                }
            }
            Spacer()
            Button(action: remove) { Image(systemName: "xmark").font(.system(size: 10)) }
                .buttonStyle(.plain).foregroundStyle(FStyle.textMuted(scheme))
                .disabled(busy)
                .accessibilityLabel("Remove \(person.name)")
                .help("Remove")
        }
        .accessibilityElement(children: .contain)
    }

    private func sendTest(kind: String, field: Field) {
        guard !busy else { return }
        busy = true
        errors[field] = nil
        Task {
            let error = await store.sendBotChannelTest(botId: botId, kind: kind, to: nil)
            busy = false
            if let error {
                show(error, at: field)
            } else {
                _ = ToastCenter.shared.show(.success, "Test message sent")
            }
            await reload()
        }
    }

    // MARK: Requests

    private func reload() async {
        let started = writes
        let result = await store.botChannels(botId: botId)
        guard started == writes, !busy else { return }
        switch result {
        case .success(let view):
            channels = view
            loadError = nil
            failedReads = 0
        case .failure(let error):
            // A passing failure keeps the last view on screen; a missing API token is said at
            // once, two failures in a row say the view may be out of date.
            loadError = error
            failedReads += 1
        }
    }

    /// One write at a time. The typed token is cleared after any answer of the daemon (saved or
    /// refused) and kept only when the daemon did not answer. `onSaved` runs on success only.
    private func write(_ field: Field, tokenSent: Bool, onSaved: @escaping () -> Void = {},
                       _ request: @escaping () async -> Result<BotChannelsDTO, BotChannelError>) {
        guard !busy else { return }
        busy = true
        writes += 1
        errors[field] = nil
        Task {
            let result = await request()
            busy = false
            writes += 1
            switch result {
            case .success(let view):
                channels = view
                loadError = nil
                failedReads = 0
                if tokenSent {
                    token = ""
                    replacingToken = false
                }
                onSaved()
                errors = errors.filter { $0.key == .telegramTest || $0.key == .imessageTest }
            case .failure(let error):
                if tokenSent, !error.keepsTypedToken { token = "" }
                show(error, at: Self.field(for: error, actedOn: field, tokenSent: tokenSent))
            }
        }
    }

    /// A missing API token is said at the top. A token refusal (by code) goes under the token
    /// field even when the switch sent it; a sender taken by another bot under the senders.
    static func field(for error: BotChannelError, actedOn field: Field, tokenSent: Bool) -> Field {
        switch error.code {
        case "bad_telegram_token", "telegram_token_in_use": return .telegramToken
        case "sender_in_use": return .imessageHandles
        default: return tokenSent && field == .telegramSwitch ? .telegramToken : field
        }
    }

    private func show(_ error: BotChannelError, at field: Field) {
        if error.needsLocalToken {
            loadError = error
        } else {
            errors[field] = error
        }
    }

    // MARK: Pieces

    private func blank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    @ViewBuilder
    private func fieldErrorText(_ field: Field) -> some View {
        if let e = errors[field] { errorText(e.message) }
    }

    private func errorText(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}
