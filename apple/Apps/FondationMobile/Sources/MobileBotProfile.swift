import FondationKit
import SwiftUI

// [bots] A bot's profile on iPhone, pushed from the chat's header, like a contact card or the
// Settings app: big face, name, "<provider> · <mode>", four action tiles, then rows with colored
// icons that push the bot's settings, a few parts per page (MobileBotSettingsTab `parts`). Every
// setting of the iPad Settings tab stays reachable from here.

/// Pages pushed from the profile.
enum MobileBotProfileDest: Hashable, Identifiable {
    case today, screen, journal, edit, proactive, autonomy, access, engine, channels, advanced
    var id: Self { self }

    var title: String {
        switch self {
        case .today: "Today"
        case .screen: "Screen"
        case .journal: "Journal"
        case .edit: "Edit"
        case .proactive: "Check in on its own"
        case .autonomy: "Autonomy"
        case .access: "Apps & folders"
        case .engine: "Engine"
        case .channels: "Channels"
        case .advanced: "Advanced"
        }
    }
}

struct MobileBotProfile: View {
    @Bindable var store: FondationStoreViewModel
    let botId: String
    /// Page pushed once at launch (`FONDATION_BOT_TAB=today|screen|journal`).
    var start: MobileBotTab?
    /// Back to the chat, from the profile or any page under it.
    let popToThread: () -> Void
    @State private var dest: MobileBotProfileDest?
    @State private var proactive = BotProactiveStore.shared
    @State private var notices = MobileBotNotices.shared
    @State private var busy = false
    @State private var started = false
    /// Proactive switch while its save runs.
    @State private var proactiveDraft: Bool?

    private var bot: Bot? { store.bots.first { $0.id == botId } }

    var body: some View {
        Group {
            if let bot {
                list(bot)
            } else {
                Text("This bot no longer exists").font(.system(size: 17, weight: .semibold)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if bot != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { dest = .edit }.accessibilityHint("Name, face and persona")
                }
            }
        }
        .navigationDestination(item: $dest) { d in destination(d) }
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .modifier(MobileHidesDock())
        .onAppear {
            guard !started else { return }
            started = true
            switch start {
            case .today: dest = .today
            case .screen: dest = .screen
            case .journal: dest = .journal
            default: break
            }
        }
        .onChange(of: bot == nil) { _, gone in if gone { popToThread() } }
    }

    // MARK: List

    private func list(_ bot: Bot) -> some View {
        List {
            Section {
                VStack(spacing: 16) {
                    identity(bot)
                    tiles(bot)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                Section {
                    MobileBotIssueCard(issue: issue, busy: busy) {
                        if store.botsStopped {
                            busy = true
                            Task { await store.resumeAllBots(); busy = false }
                        } else {
                            act("Could not start the bot again") { await store.resumeBot(bot.id) }
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            Section {
                let waiting = MobileBotsData.waiting(bot, store: store)
                row(.today, icon: "sun.max.fill", tint: T3.hex(0xFF9F0A), value: waiting > 0 ? "\(waiting)" : nil)
                checkInRow(bot)
                row(.autonomy, icon: "hand.raised.fill", tint: T3.hex(0xFF9F0A), value: bot.mode.title)
                row(.access, icon: "square.grid.2x2.fill", tint: T3.hex(0x0A84FF),
                    value: "\(bot.policy.allowedApps.count + bot.policy.allowedFolders.count)")
            }
            Section {
                row(.engine, icon: "cpu", tint: T3.hex(0x5E5CE6), value: modelLabel(bot))
                row(.channels, icon: "bubble.left.and.bubble.right.fill", tint: T3.hex(0x30D158), value: nil)
                row(.advanced, icon: "gearshape.fill", tint: T3.hex(0x8E8E93), value: nil)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 44)
        .contentMargins(.top, 0, for: .scrollContent)
    }

    private func identity(_ bot: Bot) -> some View {
        VStack(spacing: 6) {
            MobileBotRoundAvatar(bot: bot, size: 84)
                .padding(.bottom, 4)
            Text(bot.name).font(.system(size: 22, weight: .bold)).foregroundStyle(T3M.fg).lineLimit(1)
            Text("\(providerLabel(bot)) · \(bot.mode.title)").font(.system(size: 14)).foregroundStyle(T3M.muted).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: Tiles

    private func tiles(_ bot: Bot) -> some View {
        HStack(spacing: 8) {
            tile("Message", icon: "message.fill") { popToThread() }
            tile("Screen", icon: "display") { dest = .screen }
            tile("Journal", icon: "list.bullet.rectangle.fill") { dest = .journal }
            controlTile(bot)
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private func controlTile(_ bot: Bot) -> some View {
        switch bot.status {
        case .paused:
            tile("Resume", icon: "play.fill", disabled: busy || store.botsStopped) {
                act("Could not resume the bot") { await store.resumeBot(bot.id) }
            }
        case .blocked:
            tile("Try again", icon: "arrow.clockwise", disabled: busy || store.botsStopped) {
                act("Could not start the bot again") { await store.resumeBot(bot.id) }
            }
        case .idle, .working, .waitingApproval:
            tile("Pause", icon: "pause.fill", disabled: busy) {
                act("Could not pause the bot") { await store.pauseBot(bot.id) }
            }
        default:
            tile("Pause", icon: "pause.fill", disabled: true) {}
        }
    }

    private func tile(_ title: String, icon: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(height: 22)
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(T3M.primary)
            .frame(maxWidth: .infinity, minHeight: 60)
            .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(MobileBotTilePressStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(title)
    }

    // MARK: Rows

    /// Settings-app rows: 44 pt of content, 4 pt above and below.
    static let rowInsets = EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16)

    private func row(_ d: MobileBotProfileDest, icon: String, tint: Color, value: String?) -> some View {
        Button { dest = d } label: {
            HStack(spacing: 12) {
                MobileBotSettingsIcon(symbol: icon, tint: tint)
                Text(d.title).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
                Spacer(minLength: 8)
                if let value { Text(value).font(.system(size: 17)).foregroundStyle(T3M.muted).lineLimit(1) }
                MSChevron()
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .listRowInsets(Self.rowInsets)
        .listRowBackground(T3M.groupedCard)
        .accessibilityLabel([d.title, value].compactMap { $0 }.joined(separator: ", "))
    }

    /// "Check in on its own": the switch turns proactive on or off; the rest of the row pushes its details.
    private func checkInRow(_ bot: Bot) -> some View {
        let on = proactiveDraft ?? proactive.feed(bot.id)?.proactive.enabled ?? false
        return HStack(spacing: 12) {
            Button { dest = .proactive } label: {
                HStack(spacing: 12) {
                    MobileBotSettingsIcon(symbol: "clock.arrow.circlepath", tint: T3.hex(0x5E5CE6))
                    Text(MobileBotProfileDest.proactive.title).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
                    Spacer(minLength: 8)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows how often it checks in, quiet hours and briefings")
            Toggle(MobileBotProfileDest.proactive.title, isOn: Binding(get: { on }, set: { setProactive(bot, $0) }))
                .labelsHidden()
                .tint(T3M.primary)
                .disabled(proactiveDraft != nil)
        }
        .listRowInsets(Self.rowInsets)
        .listRowBackground(T3M.groupedCard)
    }

    private func setProactive(_ bot: Bot, _ on: Bool) {
        proactiveDraft = on
        Task {
            var s = await store.botProactiveSettings(bot.id) ?? BotProactiveSettings()
            s.enabled = on
            if case .failure(let e) = await store.saveBotProactiveSettings(bot.id, s) {
                notices.error(on ? "Could not turn on check-ins" : "Could not turn off check-ins", e.message)
            }
            await proactive.refresh(bot.id, store: store)
            proactiveDraft = nil
        }
    }

    // MARK: Labels

    /// "Codex", "Claude", or the native vendor ("Anthropic").
    private func providerLabel(_ bot: Bot) -> String {
        if bot.engine.isNative {
            let v = bot.engine.vendor ?? "Native"
            return v.prefix(1).uppercased() + v.dropFirst()
        }
        let id = bot.engine.providerInstanceId ?? ""
        if let label = store.providers.first(where: { $0.instanceId == id })?.label { return label }
        return id.isEmpty ? "No engine" : id.prefix(1).uppercased() + id.dropFirst()
    }

    private func modelLabel(_ bot: Bot) -> String? {
        let model = bot.engine.model ?? ""
        if !bot.engine.isNative,
           let label = store.providers.first(where: { $0.instanceId == bot.engine.providerInstanceId })?.models.first(where: { $0.id == model })?.label {
            return label
        }
        return model.isEmpty ? nil : model
    }

    // MARK: Pages

    @ViewBuilder
    private func destination(_ d: MobileBotProfileDest) -> some View {
        Group {
            if let bot {
                switch d {
                case .today:
                    MobileBotTodayTab(store: store, bot: bot, openChat: popToThread, openSettings: { dest = .proactive })
                case .screen:
                    MobileBotScreenTab(store: store, bot: bot)
                case .journal:
                    MobileBotJournalTab(store: store, bot: bot)
                case .edit:
                    MobileBotEditPage(store: store, bot: bot)
                case .proactive:
                    MobileBotSettingsTab(store: store, bot: bot, parts: [.proactive])
                case .autonomy:
                    MobileBotSettingsTab(store: store, bot: bot, parts: [.mode])
                case .access:
                    MobileBotAccessPage(store: store, bot: bot)
                case .engine:
                    MobileBotSettingsTab(store: store, bot: bot, parts: [.engine])
                case .channels:
                    MobileBotChannels(store: store, botId: bot.id)
                case .advanced:
                    MobileBotSettingsTab(store: store, bot: bot, parts: advancedParts)
                }
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(T3M.screen.ignoresSafeArea())
        .environment(\.mobileBotQuietFooters, true)
        .navigationTitle(d.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .overlay(alignment: .bottom) { MobileBotNoticeView(notices: notices) }
        .modifier(MobileHidesDock())
    }

    /// Workspace, Limits, Approvals, Team (2 bots or more), memory files, scheduled tasks, Delete.
    private var advancedParts: Set<MobileBotSettingsPart> {
        var p: Set<MobileBotSettingsPart> = [.workspace, .limits, .approvals, .memory, .userFile, .schedules, .delete]
        if store.bots.count >= 2 { p.insert(.team) }
        return p
    }

    private func act(_ failure: String, _ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { notices.error(failure, msg) }
            busy = false
        }
    }
}

/// Colored 28 pt rounded-square icon of a settings row, as in the Settings app.
struct MobileBotSettingsIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct MobileBotTilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Edit

/// Name, face and persona, saved as you go: name and face when the field is left, the persona a
/// moment after you stop typing and when the page closes. No Save button.
struct MobileBotEditPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var name = ""
    @State private var avatar = ""
    @State private var persona = ""
    @State private var personaSave: Task<Void, Never>?
    @FocusState private var focus: Field?

    private enum Field: Hashable { case name, avatar, persona }

    var body: some View {
        MSPage(spacing: 18) {
            VStack(spacing: 10) {
                MobileBotRoundAvatar(bot: previewBot, size: 84)
                TextField("Emoji", text: $avatar)
                    .focused($focus, equals: .avatar)
                    .submitLabel(.done)
                    .onSubmit(saveAvatar)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 15))
                    .frame(width: 120, height: 34)
                    .msInnerField(T3M.groupedCard)
                    .accessibilityLabel("Avatar emoji")
            }
            .frame(maxWidth: .infinity)
            MSSection("Name") {
                TextField("Name", text: $name)
                    .focused($focus, equals: .name)
                    .submitLabel(.done)
                    .onSubmit(saveName)
                    .font(MSType.body)
                    .padding(.horizontal, 16).frame(minHeight: 44)
                    .accessibilityLabel("Name")
            }
            MSSection("Persona") {
                TextEditor(text: $persona)
                    .focused($focus, equals: .persona)
                    .font(.system(size: 15))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 180)
                    .padding(10)
                    .accessibilityLabel("Persona")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: bot.id) {
            name = bot.name
            avatar = bot.avatar
            persona = bot.persona
        }
        .onChange(of: focus) { old, _ in
            if old == .name { saveName() }
            if old == .avatar { saveAvatar() }
            if old == .persona { savePersona() }
        }
        .onChange(of: persona) { _, _ in
            personaSave?.cancel()
            personaSave = Task {
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { savePersona() }
            }
        }
        .onDisappear {
            personaSave?.cancel()
            saveName()
            saveAvatar()
            savePersona()
        }
    }

    private var previewBot: Bot {
        var b = bot
        b.avatar = avatar
        return b
    }

    private func saveName() {
        let v = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { name = bot.name; return }
        if v != bot.name { apply(.name(v)) }
    }

    private func saveAvatar() {
        let v = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        if v != bot.avatar { apply(.avatar(v)) }
    }

    private func savePersona() {
        if persona != bot.persona { apply(.persona(persona)) }
    }

    private func apply(_ change: BotSettingsChange) {
        let id = bot.id
        Task { _ = await MobileBotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}

// MARK: - Apps & folders

/// Allowed apps by name and icon (bundle ID below), allowed folders; swipe left to remove.
struct MobileBotAccessPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var newApp = ""
    @State private var newFolder = ""
    @State private var choosingFolder = false
    @State private var macHome: String?
    /// Removed here, until the bot comes back without them.
    @State private var removed: Set<String> = []
    @FocusState private var focus: Field?

    private enum Field: Hashable { case app, folder }

    private var apps: [String] { bot.policy.allowedApps.filter { !removed.contains("app:" + $0) } }
    private var folders: [String] { bot.policy.allowedFolders.filter { !removed.contains("folder:" + $0) } }

    var body: some View {
        List {
            Section("Apps") {
                if apps.isEmpty {
                    Text("No apps yet").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        .listRowBackground(T3M.groupedCard)
                }
                ForEach(apps, id: \.self) { id in
                    let app = MobileBotApp.from(bundleId: id)
                    HStack(spacing: 12) {
                        MobileBotAppTile(app: app, size: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(app.name).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
                            Text(id).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(T3M.groupedCard)
                    .accessibilityElement(children: .combine)
                }
                .onDelete { idx in
                    let list = apps
                    for i in idx { remove("app:" + list[i], .removeApp(list[i])) }
                }
                addRow("Bundle ID, like com.apple.Notes", text: $newApp, field: .app, label: "Add app", add: addApp)
            }
            Section("Folders") {
                if folders.isEmpty {
                    Text("No folders yet").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        .listRowBackground(T3M.groupedCard)
                }
                ForEach(folders, id: \.self) { path in
                    HStack(spacing: 12) {
                        MobileBotSettingsIcon(symbol: "folder.fill", tint: T3.hex(0x0A84FF))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.folderName(path)).font(.system(size: 17)).foregroundStyle(T3M.fg).lineLimit(1)
                            Text(path).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(T3M.groupedCard)
                    .accessibilityElement(children: .combine)
                }
                .onDelete { idx in
                    let list = folders
                    for i in idx { remove("folder:" + list[i], .removeFolder(list[i])) }
                }
                addRow("~/Documents/Invoices", text: $newFolder, field: .folder, label: "Add folder", add: addFolder)
                Button { choosingFolder = true } label: {
                    Label("Choose a folder on the Mac", systemImage: "folder.badge.plus")
                        .font(.system(size: 17)).foregroundStyle(T3M.primary)
                        .frame(minHeight: 44)
                }
                .listRowBackground(T3M.groupedCard)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 44)
        .scrollDismissesKeyboard(.interactively)
        .sheet(isPresented: $choosingFolder) {
            MobileBotFolderPicker(base: store.baseURL) { allowFolder($0) }
        }
        .task(id: bot.id) {
            if macHome == nil { macHome = await MobileAddProjectAPI.browse(store.baseURL, path: nil)?.home }
        }
        .onChange(of: bot.policy) { _, _ in removed = [] }
    }

    static func folderName(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? path
    }

    private func addRow(_ placeholder: String, text: Binding<String>, field: Field, label: String, add: @escaping () -> Void) -> some View {
        let empty = text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: 8) {
            TextField(placeholder, text: text)
                .font(.system(size: 16))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: field)
                .submitLabel(.done)
                .onSubmit(add)
                .accessibilityLabel(field == .app ? "App bundle ID" : "Folder path")
            Button(action: add) {
                Image(systemName: "plus.circle.fill").font(.system(size: 22)).foregroundStyle(T3M.primary)
            }
            .buttonStyle(.plain)
            .disabled(empty)
            .opacity(empty ? 0.4 : 1)
            .accessibilityLabel(label)
        }
        .frame(minHeight: 44)
        .listRowBackground(T3M.groupedCard)
    }

    private func addApp() {
        let id = newApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        if !bot.policy.allowedApps.contains(id) { apply(.addApp(id)) }
    }

    private func addFolder() {
        let path = newFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        newFolder = ""
        allowFolder(path)
    }

    private func allowFolder(_ path: String) {
        let key = MobileBotSettingsTab.folderKey(path, home: macHome)
        if !bot.policy.allowedFolders.contains(where: { MobileBotSettingsTab.folderKey($0, home: macHome) == key }) { apply(.addFolder(path)) }
    }

    private func remove(_ key: String, _ change: BotSettingsChange) {
        removed.insert(key)
        let id = bot.id
        Task {
            if !(await MobileBotSettingsWriter.shared(for: id).apply(change, to: id, store: store)) { removed.remove(key) }
        }
    }

    private func apply(_ change: BotSettingsChange) {
        let id = bot.id
        Task { _ = await MobileBotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}
