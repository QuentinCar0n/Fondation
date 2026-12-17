import AppKit
import FondationKit
import SwiftUI

/// Channels of a bot (Telegram, iMessage) in its Settings tab. Every change is sent at once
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

    /// Where a refusal is shown: the field or control the user acted on.
    enum Field: Hashable {
        case telegramSwitch, telegramToken, telegramIds, telegramTest
        case imessageSwitch, imessageHandles, imessageTest
    }

    static let fullDiskAccessURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    var body: some View {
        SSection(quiet ? "" : "Channels", subtitle: quiet ? "" : "Talk to this bot from Telegram or Messages. Only the senders listed here reach it.") {
            if let loadError, loadError.needsLocalToken || channels == nil {
                SBlock { errorText(loadError.message) }
            } else if channels == nil {
                SBlock { ProgressView().controlSize(.small) }
            }
            if channels != nil, failedReads >= 2, loadError?.needsLocalToken != true {
                SBlock { errorText("Could not refresh. The settings below may be out of date.") }
            }
            if channels != nil {
                telegramRows
                imessageRows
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

    @ViewBuilder
    private var telegramRows: some View {
        let t = telegram
        SRow("Telegram", t?.botUsername.map { "@\($0)" } ?? "Create a bot with @BotFather, then paste its token below.") {
            SSwitch(isOn: Binding(get: { t?.enabled ?? false }, set: { setTelegram($0) }), label: "Telegram")
                .disabled(busy)
        }
        fieldError(.telegramSwitch)
        SStackRow("Bot token", "Kept in the daemon's vault on this Mac, never shown again.") {
            if t?.hasToken == true {
                HStack(spacing: 6) {
                    Circle().fill(FondationPalette.doneGreen).frame(width: 7, height: 7)
                    Text("Token saved").font(SFont.ui(12.5, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                }
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 8) {
                SecureField("", text: $token, prompt: Text("Paste the token from @BotFather"))
                    .textFieldStyle(.plain).font(SFont.ui(13))
                    .padding(.horizontal, 8).frame(height: 28).frame(maxWidth: .infinity).sField()
                    .accessibilityLabel("Telegram bot token")
                    .onSubmit(saveToken)
                SSmallButton("Save token", prominent: !blank(token)) { saveToken() }
                    .disabled(blank(token) || busy)
            }
            fieldErrorText(.telegramToken)
        }
        SStackRow("Allowed users", "Telegram user ids whose messages go to this bot.") {
            let ids = t?.allowedUserIds ?? []
            if ids.isEmpty {
                Text("None yet").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
            } else {
                ForgeFlowLayout(spacing: 6) {
                    ForEach(ids, id: \.self) { id in
                        SChip(text: String(id)) { removeUserId(id) }
                    }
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
        SStackRow("Recent unknown senders", "Message your bot once, then allow yourself here.") {
            let allowed = Set(t?.allowedUserIds ?? [])
            let unknown = (t?.recentUnknown ?? []).filter { s in s.userId.map { !allowed.contains($0) } ?? true }
            if unknown.isEmpty {
                Text("No one yet").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
            } else {
                ForEach(unknown) { sender in
                    HStack(spacing: 8) {
                        Text(verbatim: sender.name).font(.system(size: 13)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                        Text(verbatim: sender.id).font(.system(size: 12).monospacedDigit()).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                        Spacer()
                        if let uid = sender.userId {
                            SSmallButton("Allow", icon: "plus") { addUserId(uid) }
                                .disabled(busy)
                                .accessibilityLabel("Allow \(sender.name)")
                        }
                    }
                }
            }
        }
        if let t {
            statusRows(t.status, enabled: t.enabled, kind: "telegram", test: .telegramTest,
                       canTest: t.enabled && !t.allowedUserIds.isEmpty)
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

    @ViewBuilder
    private var imessageRows: some View {
        let m = imessage
        SRow("iMessage", "Uses the Apple ID signed in to Messages on this Mac.") {
            SSwitch(isOn: Binding(get: { m?.enabled ?? false }, set: { setIMessage($0) }), label: "iMessage")
                .disabled(busy)
        }
        fieldError(.imessageSwitch)
        SStackRow("Allowed senders", "Every message from these senders goes to this bot. Use a separate Apple ID for bots.") {
            let handles = m?.allowedHandles ?? []
            if handles.isEmpty {
                Text("None yet").font(.system(size: 12.5)).foregroundStyle(T3.textMuted(scheme))
            } else {
                ForEach(handles, id: \.self) { handle in
                    HStack(spacing: 8) {
                        Text(verbatim: handle).font(.system(size: 13)).foregroundStyle(T3.textStrong(scheme)).lineLimit(1)
                        Spacer()
                        Button { removeHandle(handle) } label: { Image(systemName: "xmark").font(.system(size: 10)) }
                            .buttonStyle(.plain).foregroundStyle(T3.textMuted(scheme))
                            .disabled(busy)
                            .accessibilityLabel("Remove sender")
                            .help("Remove")
                    }
                }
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
        if let m {
            statusRows(m.status, enabled: m.enabled, kind: "imessage", test: .imessageTest,
                       canTest: m.enabled && !m.allowedHandles.isEmpty)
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

    @ViewBuilder
    private func statusRows(_ status: BotChannelStatusDTO, enabled: Bool, kind: String, test: Field, canTest: Bool) -> some View {
        let health = BotChannelHealth.label(status, enabled: enabled)
        SStackRow(kind == "imessage" ? "iMessage status" : "Telegram status",
                  "Ignored messages from unknown senders: \(status.ignoredUnknown)") {
            HStack(alignment: .center, spacing: 8) {
                Circle().fill(dotColor(status.health, isError: health.isError, enabled: enabled)).frame(width: 7, height: 7)
                Text(verbatim: health.text).font(SFont.ui(12.5, .medium))
                    .foregroundStyle(health.isError ? FondationPalette.diffRed : SettingsColors.muted(scheme))
                    .lineLimit(2).textSelection(.enabled)
                Spacer()
                // Decided on the daemon's code, never on the text.
                if kind == "imessage", status.needsFullDiskAccess {
                    SSmallButton("Open Settings", icon: "gearshape") { NSWorkspace.shared.open(Self.fullDiskAccessURL) }
                        .help("Open Full Disk Access in System Settings")
                }
                SSmallButton("Send test message", icon: "paperplane") { sendTest(kind: kind, field: test) }
                    .disabled(!canTest || busy)
                    .help(canTest ? "Sends a short message to the first allowed sender" : "Turn the channel on and allow a sender first")
            }
            .accessibilityElement(children: .contain)
            fieldErrorText(test)
        }
    }

    private func dotColor(_ health: String, isError: Bool, enabled: Bool) -> Color {
        if isError { return FondationPalette.diffRed }
        guard enabled else { return T3.textMuted(scheme) }
        return health == "connected" ? FondationPalette.doneGreen : FondationPalette.amber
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
                if tokenSent { token = "" }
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
    private func fieldError(_ field: Field) -> some View {
        if let e = errors[field] {
            errorText(e.message).padding(.horizontal, 16).padding(.bottom, 10)
        }
    }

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
