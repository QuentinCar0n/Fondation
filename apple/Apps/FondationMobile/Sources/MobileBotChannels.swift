import FondationKit
import SwiftUI

/// [bots P3] Channels of a bot on iPhone and iPad, pushed from its Settings and shown as the last
/// step of the New bot sheet: Telegram and iMessage, one card each with a guide that checks itself
/// ([BOT-10], `BotChannelGuide`), the same as the Mac (BotChannelsSettings.swift), in a native `Form`.
/// Every change goes to the daemon at once through the store's connection (Fondation Connect
/// when the Mac is remote). The Telegram token is typed in a `SecureField`, sent once and never
/// shown back: the daemon only says whether it holds one ("Token saved"). Full Disk Access is
/// granted on the Mac, so there is no Open Settings button here: a footer says so when the
/// daemon's status code asks for it. The view reloads every 5 s while it is on screen; a read
/// is never applied over a write that ran meanwhile.
struct MobileBotChannels: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String

    @State private var view: BotChannelsDTO?
    @State private var loadError: BotChannelError?
    /// A refusal that concerns the whole form (the daemon's API token is missing).
    @State private var formError: String?
    @State private var errors: [Field: String] = [:]
    @State private var busy: Set<String> = []
    /// Bumped before and after every write: a read that started before it is not applied over
    /// its answer (an older list would come back, and the next save would drop a sender).
    @State private var writes = 0
    /// Reads that failed in a row since the last one that worked.
    @State private var failedReads = 0
    @State private var tests: [String: (text: String, isError: Bool)] = [:]
    @State private var token = ""
    @State private var newUserId = ""
    @State private var newHandle = ""
    /// The token field shows again under a saved token after "Replace".
    @State private var replacingToken = false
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
                if failedReads >= 2, formError == nil {
                    Section {
                        Text("Could not refresh. The settings below may be out of date.")
                            .font(.footnote).foregroundStyle(FondationPalette.diffRed)
                    }
                }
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

    /// [BOT-10] One card per channel: status in the header, a numbered guide that checks
    /// itself, the test, then the people allowed and what was ignored.
    @ViewBuilder
    private var telegramSections: some View {
        let t = tg
        let has = view?.telegram != nil
        Section {
            Toggle("Use Telegram", isOn: Binding(get: { t.enabled }, set: { on in Task { await setTelegram(on) } }))
                .disabled(busy.contains(Self.telegram))
            errorRow(.telegramSwitch)
            ForEach(BotChannelGuide.telegram(has ? t : nil)) { step in
                VStack(alignment: .leading, spacing: 10) {
                    BotChannelStepRow(step) { telegramAccessory(step, t) }
                    telegramStepBody(step, t)
                }
            }
            statusError(t.status, enabled: t.enabled)
            testRow(kind: Self.telegram, canTest: t.enabled && !t.allowedUserIds.isEmpty)
        } header: {
            channelHeader("Telegram", status: has ? t.status : nil, enabled: t.enabled)
        } footer: {
            Text("Only the people you allow reach this bot.")
        }

        Section {
            ForEach(BotChannelGuide.telegramPeople(has ? t : nil)) { person in
                personRow(person)
                    .swipeActions {
                        Button("Remove", role: .destructive) { Task { if let id = Int64(person.id) { await removeUserId(id) } } }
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
            Text("Allowed people")
        } footer: {
            Text(BotChannelGuide.ignoredText(t.status).map { "Ignored: \($0). Swipe a person to remove them." }
                 ?? "Swipe a person to remove them.")
        }
    }

    @ViewBuilder
    private func telegramAccessory(_ step: BotChannelGuideStep, _ t: TelegramChannelDTO) -> some View {
        switch step.kind {
        case .createBot where step.state != .done:
            Link("Open", destination: BotChannelGuide.botFatherURL)
                .font(.subheadline.weight(.medium))
                .accessibilityLabel("Open BotFather in Telegram")
        case .pasteToken where t.hasToken && !replacingToken:
            Button("Replace") { replacingToken = true }
                .font(.subheadline.weight(.medium)).buttonStyle(.borderless)
                .accessibilityLabel("Replace the bot token")
        case .allowYourself where step.state != .done:
            if let url = step.link {
                Link("Open chat", destination: url)
                    .font(.subheadline.weight(.medium))
                    .accessibilityLabel("Open your bot in Telegram")
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func telegramStepBody(_ step: BotChannelGuideStep, _ t: TelegramChannelDTO) -> some View {
        switch step.kind {
        case .pasteToken where !t.hasToken || replacingToken || step.state == .needsAction:
            HStack(spacing: 8) {
                SecureField("Token from @BotFather", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .token)
                    .submitLabel(.done)
                    .onSubmit { Task { await saveToken() } }
                    .accessibilityLabel("Bot token")
                Button("Save") { Task { await saveToken() } }
                    .buttonStyle(.borderless)
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy.contains(Self.telegram))
            }
            .padding(.leading, 34)
            errorRow(.token).padding(.leading, 34)
        case .allowYourself:
            ForEach(BotChannelGuide.telegramWaiting(t)) { sender in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: sender.name).lineLimit(1)
                        Text(verbatim: sender.id).font(.footnote).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if let uid = sender.userId {
                        Button("Allow") { Task { await allow(uid) } }
                            .fAccentProminentButton(glass: false).controlSize(.small)
                            .disabled(busy.contains(Self.telegram))
                            .accessibilityLabel("Allow \(sender.name)")
                    }
                }
                .padding(.leading, 34)
            }
        default:
            EmptyView()
        }
    }

    private func setTelegram(_ on: Bool) async {
        if on {
            let typed = token
            let blank = typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            await saveTelegram(enabled: true, token: typed, ids: tg.allowedUserIds, field: blank ? .telegramSwitch : .token)
        } else {
            await run(Self.telegram, field: .telegramSwitch) { await store.disableBotChannel(botId: botId, kind: Self.telegram) }
        }
    }

    private func saveToken() async {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        focus = nil
        await saveTelegram(enabled: tg.enabled, token: token, ids: tg.allowedUserIds, field: .token)
    }

    /// The typed id stays in the field until the daemon saves it: a refusal keeps it to fix.
    private func addUserId() async {
        guard let id = Int64(newUserId.trimmingCharacters(in: .whitespaces)), id > 0 else {
            errors[.userIds] = "A Telegram user ID is a positive number."
            return
        }
        focus = nil
        guard !tg.allowedUserIds.contains(id) else { newUserId = ""; return }
        await saveTelegram(enabled: tg.enabled, token: nil, ids: tg.allowedUserIds + [id], field: .userIds,
                           onSaved: { newUserId = "" })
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
    private func saveTelegram(enabled: Bool, token sent: String?, ids: [Int64], field: Field,
                              onSaved: () -> Void = {}) async {
        let sendsToken = !(sent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        await run(Self.telegram, field: field, onError: { e in
            if sendsToken, !e.keepsTypedToken { token = "" }
        }, onSuccess: {
            if sendsToken {
                token = ""
                replacingToken = false
            }
            onSaved()
        }) {
            await store.saveTelegramChannel(botId: botId, enabled: enabled, token: sendsToken ? sent : nil, allowedUserIds: ids)
        }
    }

    // MARK: iMessage

    private var im: IMessageChannelDTO {
        view?.imessage ?? IMessageChannelDTO(enabled: false, status: BotChannelStatusDTO(health: "disabled"))
    }

    /// Same card as Telegram. The permissions live on the Mac: a missing one says so, with no
    /// button (Full Disk Access and Automation are granted there).
    @ViewBuilder
    private var imessageSections: some View {
        let m = im
        let has = view?.imessage != nil
        Section {
            Toggle("Use iMessage", isOn: Binding(get: { m.enabled }, set: { on in Task { await setIMessage(on) } }))
                .disabled(busy.contains(Self.imessage))
            errorRow(.imessageSwitch)
            ForEach(BotChannelGuide.imessage(has ? m : nil)) { step in
                BotChannelStepRow(step) {
                    if step.state == .needsAction, step.kind == .fullDiskAccess || step.kind == .automation {
                        Text("Open Settings on the Mac").font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
            statusError(m.status, enabled: m.enabled)
            testRow(kind: Self.imessage, canTest: m.enabled && !m.allowedHandles.isEmpty)
        } header: {
            channelHeader("iMessage", status: has ? m.status : nil, enabled: m.enabled)
        } footer: {
            Text("Uses the Apple ID signed in to Messages on the Mac. Use a separate Apple ID for bots.")
        }

        Section {
            ForEach(BotChannelGuide.imessagePeople(has ? m : nil)) { person in
                personRow(person)
                    .swipeActions {
                        Button("Remove", role: .destructive) { Task { await removeHandle(person.id) } }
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
            Text("Allowed people")
        } footer: {
            Text(BotChannelGuide.ignoredText(m.status).map { "Ignored: \($0). Every message from these senders goes to this bot." }
                 ?? "Every message from these senders goes to this bot.")
        }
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

    private func channelHeader(_ title: String, status: BotChannelStatusDTO?, enabled: Bool) -> some View {
        // Side by side while both fit on one line, else the status goes under the name.
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                BotChannelStatusBadge(status, enabled: enabled).textCase(nil).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                BotChannelStatusBadge(status, enabled: enabled).textCase(nil)
            }
        }
    }

    /// The daemon's full error, only when there is one.
    @ViewBuilder
    private func statusError(_ status: BotChannelStatusDTO, enabled: Bool) -> some View {
        let health = BotChannelHealth.label(status, enabled: enabled)
        if health.isError {
            Text(verbatim: health.text).font(.footnote).foregroundStyle(FondationPalette.diffRed)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func testRow(kind: String, canTest: Bool) -> some View {
        Button {
            Task { await sendTest(kind) }
        } label: {
            HStack {
                Label("Send test message", systemImage: "paperplane")
                if busy.contains("test-\(kind)") {
                    Spacer()
                    ProgressView()
                }
            }
        }
        .disabled(!canTest || busy.contains("test-\(kind)"))
        .accessibilityHint(canTest ? "Sends a short message to the first allowed person" : "Turn the channel on and allow someone first")
        if let result = tests[kind] {
            Text(verbatim: result.text).font(.footnote)
                .foregroundStyle(result.isError ? FondationPalette.diffRed : Color.secondary)
        }
    }

    /// A person: the name first, the raw id under it.
    private func personRow(_ person: BotChannelPerson) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: person.name).lineLimit(1).truncationMode(.middle)
            if let sub = person.subtitle {
                Text(verbatim: sub).font(.footnote).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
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

    /// One settings write at a time across both channels (as on the Mac): each answer carries the
    /// whole view, so two writes answered out of order could show, then resave, a stale list. The
    /// daemon's view replaces the shown one on success; a refusal goes under `field`, or at the form
    /// level when it asks for the API token.
    private func run(_ channel: String, field: Field, onError: (BotChannelError) -> Void = { _ in },
                     onSuccess: () -> Void = {},
                     _ request: () async -> Result<BotChannelsDTO, BotChannelError>) async {
        guard !busy.contains(Self.telegram), !busy.contains(Self.imessage) else { return }
        busy.insert(channel)
        writes += 1
        errors[field] = nil
        let result = await request()
        busy.remove(channel)
        writes += 1
        switch result {
        case .success(let fresh):
            view = fresh
            formError = nil
            failedReads = 0
            // Every field error goes: the daemon's view now says what holds.
            errors = [:]
            onSuccess()
        case .failure(let e):
            onError(e)
            if e.needsLocalToken { formError = e.message } else { errors[field] = e.message }
        }
    }

    /// Skipped while a write runs, and when one started or ended after this read was sent: its
    /// answer is newer than this read (a test message changes no settings).
    private func reload() async {
        let started = writes
        let result = await store.botChannels(botId: botId)
        guard started == writes, busy.subtracting(["test-\(Self.telegram)", "test-\(Self.imessage)"]).isEmpty else { return }
        switch result {
        case .success(let fresh):
            view = fresh
            loadError = nil
            failedReads = 0
            if formError != nil, busy.isEmpty { formError = nil }
        case .failure(let e):
            // A refresh that fails keeps the last view; the first one shows why, two in a row
            // say the view may be out of date.
            if e.needsLocalToken { formError = e.message }
            if view == nil { loadError = e }
            failedReads += 1
        }
    }
}
