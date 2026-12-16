import FondationKit
import SwiftUI

/// [bots P3] Channels of a bot on iPhone and iPad, pushed from its Settings: Telegram and
/// iMessage, same sections and texts as the Mac (BotChannelsSettings.swift), in a native `Form`.
/// Every change goes to the daemon at once through the store's connection (Fondation Connect
/// when the Mac is remote). The Telegram token is typed in a `SecureField`, sent once and never
/// shown back: the daemon only says whether it holds one ("Token saved"). Full Disk Access is
/// granted on the Mac, so there is no Open Settings button here. The view reloads every 5 s
/// while it is on screen.
struct MobileBotChannels: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String

    @State private var view: BotChannelsDTO?
    @State private var loadError: BotChannelError?
    /// A refusal that concerns the whole form (the daemon's API token is missing).
    @State private var formError: String?
    @State private var errors: [Field: String] = [:]
    @State private var busy: Set<String> = []
    @State private var tests: [String: (text: String, isError: Bool)] = [:]
    @State private var token = ""
    @State private var newUserId = ""
    @State private var newHandle = ""
    @FocusState private var focus: Field?

    /// Where a refusal is shown: under the row the action came from.
    private enum Field: Hashable { case telegramSwitch, token, userIds, imessageSwitch, handles }

    private static let telegram = "telegram"
    private static let imessage = "imessage"

    var body: some View {
        Form {
            if let formError, formError != loadError?.message {
                Section {
                    Text(formError).font(.footnote).foregroundStyle(FondationPalette.diffRed)
                }
            }
            if view == nil {
                Section {
                    if let loadError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(loadError.message).font(.footnote).foregroundStyle(FondationPalette.diffRed)
                            Button("Try again") { Task { await reload() } }
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
            } else {
                telegramSections
                imessageSections
            }
        }
        .navigationTitle("Channels")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        // Tied to the view: cancelled when it leaves the screen.
        .task(id: botId) {
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Telegram

    private var tg: TelegramChannelDTO {
        view?.telegram ?? TelegramChannelDTO(enabled: false, hasToken: false, status: BotChannelStatusDTO(health: "disabled"))
    }

    @ViewBuilder
    private var telegramSections: some View {
        let t = tg
        Section {
            Toggle("Telegram", isOn: Binding(get: { t.enabled }, set: { on in Task { await setTelegram(on) } }))
                .disabled(busy.contains(Self.telegram))
            errorRow(.telegramSwitch)
            VStack(alignment: .leading, spacing: 4) {
                Text("Bot token").font(.subheadline)
                HStack(spacing: 8) {
                    SecureField("Paste the token from @BotFather", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.password)
                        .focused($focus, equals: .token)
                        .submitLabel(.done)
                        .onSubmit { Task { await saveToken() } }
                        .accessibilityLabel("Bot token")
                    Button("Save") { Task { await saveToken() } }
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy.contains(Self.telegram))
                }
                if t.hasToken {
                    Text("Token saved").font(.footnote).foregroundStyle(.secondary)
                }
            }
            errorRow(.token)
            if let name = t.botUsername {
                LabeledContent("Bot") { Text(verbatim: "@\(name)").lineLimit(1).truncationMode(.middle) }
            }
        } header: {
            Text("Telegram")
        } footer: {
            Text("An empty token field keeps the saved token.")
        }

        Section {
            ForEach(t.allowedUserIds, id: \.self) { id in
                Text(verbatim: String(id)).monospacedDigit().lineLimit(1)
                    .swipeActions {
                        Button("Remove", role: .destructive) { Task { await removeUserId(id) } }
                    }
            }
            HStack(spacing: 8) {
                TextField("Telegram user ID", text: $newUserId)
                    .keyboardType(.numberPad)
                    .focused($focus, equals: .userIds)
                    .accessibilityLabel("Telegram user ID")
                Button("Add") { Task { await addUserId() } }
                    .disabled(Int64(newUserId.trimmingCharacters(in: .whitespaces)) == nil || busy.contains(Self.telegram))
            }
            errorRow(.userIds)
        } header: {
            Text("Allowed Telegram users")
        } footer: {
            Text("Messages from anyone else are ignored and counted. Swipe a row to remove it.")
        }

        Section {
            if t.recentUnknown.isEmpty {
                Text("None yet").foregroundStyle(.secondary)
            }
            ForEach(t.recentUnknown) { sender in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: sender.name).lineLimit(1)
                        Text(verbatim: sender.id).font(.footnote).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if let uid = sender.userId, !t.allowedUserIds.contains(uid) {
                        Button("Allow") { Task { await allow(uid) } }
                            .buttonStyle(.borderless)
                            .disabled(busy.contains(Self.telegram))
                            .accessibilityLabel("Allow \(sender.name)")
                    }
                }
            }
        } header: {
            Text("Recent unknown senders")
        } footer: {
            Text("Message your bot once, then allow yourself here.")
        }

        statusSection(kind: Self.telegram, status: t.status, enabled: t.enabled)
    }

    private func setTelegram(_ on: Bool) async {
        if on {
            let typed = token
            await saveTelegram(enabled: true, token: typed, ids: tg.allowedUserIds, field: typed.isEmpty ? .telegramSwitch : .token)
        } else {
            await run(Self.telegram, field: .telegramSwitch) { await store.disableBotChannel(botId: botId, kind: Self.telegram) }
        }
    }

    private func saveToken() async {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        focus = nil
        await saveTelegram(enabled: tg.enabled, token: token, ids: tg.allowedUserIds, field: .token)
    }

    private func addUserId() async {
        guard let id = Int64(newUserId.trimmingCharacters(in: .whitespaces)), id > 0 else {
            errors[.userIds] = "A Telegram user ID is a positive number."
            return
        }
        newUserId = ""
        focus = nil
        guard !tg.allowedUserIds.contains(id) else { return }
        await saveTelegram(enabled: tg.enabled, token: nil, ids: tg.allowedUserIds + [id], field: .userIds)
    }

    private func removeUserId(_ id: Int64) async {
        await saveTelegram(enabled: tg.enabled, token: nil, ids: tg.allowedUserIds.filter { $0 != id }, field: .userIds)
    }

    private func allow(_ id: Int64) async {
        guard !tg.allowedUserIds.contains(id) else { return }
        await saveTelegram(enabled: tg.enabled, token: nil, ids: tg.allowedUserIds + [id], field: .userIds)
    }

    /// `token` nil or blank keeps the saved one. The typed token stays in its field only when
    /// the Mac did not answer; after any answer it is cleared.
    private func saveTelegram(enabled: Bool, token sent: String?, ids: [Int64], field: Field) async {
        let sendsToken = !(sent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        await run(Self.telegram, field: field, onError: { e in
            if sendsToken, !e.keepsTypedToken { token = "" }
        }, onSuccess: {
            if sendsToken { token = "" }
        }) {
            await store.saveTelegramChannel(botId: botId, enabled: enabled, token: sendsToken ? sent : nil, allowedUserIds: ids)
        }
    }

    // MARK: iMessage

    private var im: IMessageChannelDTO {
        view?.imessage ?? IMessageChannelDTO(enabled: false, status: BotChannelStatusDTO(health: "disabled"))
    }

    @ViewBuilder
    private var imessageSections: some View {
        let m = im
        Section {
            Toggle("iMessage", isOn: Binding(get: { m.enabled }, set: { on in Task { await setIMessage(on) } }))
                .disabled(busy.contains(Self.imessage))
            errorRow(.imessageSwitch)
        } header: {
            Text("iMessage")
        } footer: {
            Text("Grant Full Disk Access to FondationComputerHelper on the Mac.")
        }

        Section {
            ForEach(m.allowedHandles, id: \.self) { handle in
                Text(verbatim: handle).lineLimit(1).truncationMode(.middle)
                    .swipeActions {
                        Button("Remove", role: .destructive) { Task { await removeHandle(handle) } }
                    }
            }
            HStack(spacing: 8) {
                TextField("+33612345678 or name@icloud.com", text: $newHandle)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .handles)
                    .submitLabel(.done)
                    .onSubmit { Task { await addHandle() } }
                    .accessibilityLabel("iMessage sender")
                Button("Add") { Task { await addHandle() } }
                    .disabled(newHandle.trimmingCharacters(in: .whitespaces).isEmpty || busy.contains(Self.imessage))
            }
            errorRow(.handles)
        } header: {
            Text("Allowed senders")
        } footer: {
            Text("Every message from these senders goes to this bot. Use a separate Apple ID for bots.")
        }

        statusSection(kind: Self.imessage, status: m.status, enabled: m.enabled)
    }

    private func setIMessage(_ on: Bool) async {
        if on {
            await saveIMessage(enabled: true, handles: im.allowedHandles, field: .imessageSwitch)
        } else {
            await run(Self.imessage, field: .imessageSwitch) { await store.disableBotChannel(botId: botId, kind: Self.imessage) }
        }
    }

    private func addHandle() async {
        let handle = newHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !handle.isEmpty else { return }
        focus = nil
        guard !im.allowedHandles.contains(handle) else { newHandle = ""; return }
        await run(Self.imessage, field: .handles, onSuccess: { newHandle = "" }) {
            await store.saveIMessageChannel(botId: botId, enabled: im.enabled, allowedHandles: im.allowedHandles + [handle])
        }
    }

    private func removeHandle(_ handle: String) async {
        await saveIMessage(enabled: im.enabled, handles: im.allowedHandles.filter { $0 != handle }, field: .handles)
    }

    private func saveIMessage(enabled: Bool, handles: [String], field: Field) async {
        await run(Self.imessage, field: field) {
            await store.saveIMessageChannel(botId: botId, enabled: enabled, allowedHandles: handles)
        }
    }

    // MARK: Status and test

    private func statusSection(kind: String, status: BotChannelStatusDTO, enabled: Bool) -> some View {
        let health = BotChannelHealth.label(status, enabled: enabled)
        let color: Color = health.isError ? FondationPalette.diffRed
            : (status.health == "connected" && enabled ? FondationPalette.doneGreen : Color.secondary)
        return Section {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(verbatim: health.text)
                    .foregroundStyle(health.isError ? FondationPalette.diffRed : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Status: \(health.text)")
            Text("Ignored messages from unknown senders: \(status.ignoredUnknown)")
                .font(.footnote).foregroundStyle(.secondary)
            Button {
                Task { await sendTest(kind) }
            } label: {
                HStack {
                    Text("Send test message")
                    if busy.contains("test-\(kind)") {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(!enabled || busy.contains("test-\(kind)"))
            if let result = tests[kind] {
                Text(verbatim: result.text).font(.footnote)
                    .foregroundStyle(result.isError ? FondationPalette.diffRed : Color.secondary)
            }
        } header: {
            Text(kind == Self.telegram ? "Telegram status" : "iMessage status")
        }
    }

    private func sendTest(_ kind: String) async {
        busy.insert("test-\(kind)")
        tests[kind] = nil
        let error = await store.sendBotChannelTest(botId: botId, kind: kind, to: nil)
        busy.remove("test-\(kind)")
        if let error, error.needsLocalToken {
            formError = error.message
        } else if let error {
            tests[kind] = (error.message, true)
        } else {
            tests[kind] = ("Test message sent.", false)
        }
    }

    // MARK: Requests

    @ViewBuilder
    private func errorRow(_ field: Field) -> some View {
        if let text = errors[field] {
            Text(verbatim: text).font(.footnote).foregroundStyle(FondationPalette.diffRed)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One write at a time per channel. The daemon's view replaces the shown one on success; a
    /// refusal goes under `field`, or at the form level when it asks for the API token.
    private func run(_ channel: String, field: Field, onError: (BotChannelError) -> Void = { _ in },
                     onSuccess: () -> Void = {},
                     _ request: () async -> Result<BotChannelsDTO, BotChannelError>) async {
        guard !busy.contains(channel) else { return }
        busy.insert(channel)
        errors[field] = nil
        let result = await request()
        busy.remove(channel)
        switch result {
        case .success(let fresh):
            view = fresh
            formError = nil
            onSuccess()
        case .failure(let e):
            onError(e)
            if e.needsLocalToken { formError = e.message } else { errors[field] = e.message }
        }
    }

    private func reload() async {
        switch await store.botChannels(botId: botId) {
        case .success(let fresh):
            view = fresh
            loadError = nil
            if formError != nil, busy.isEmpty { formError = nil }
        case .failure(let e):
            // A refresh that fails keeps the last view; the first one shows why.
            if e.needsLocalToken { formError = e.message }
            if view == nil { loadError = e }
        }
    }
}
