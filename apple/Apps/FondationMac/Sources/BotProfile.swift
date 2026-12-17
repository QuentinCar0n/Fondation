import AppKit
import FondationKit
import SwiftUI

// [bots] A bot's profile on the Mac, in the main column, like a contact card over System Settings
// rows: big face, name, "<provider> · <mode>" and Edit, four action tiles (Message, Screen,
// Journal, Pause or Resume), then grouped rows with colored icons that open their page in the same
// column (`BotProfilePage`). Every setting of the former Settings tab stays reachable from here.

struct BotProfile: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @Binding var tab: BotTab
    @State private var nav = BotPageNav.shared
    @State private var proactive = BotProactiveStore.shared
    @State private var busy = false
    /// Proactive switch while its save runs.
    @State private var proactiveDraft: Bool?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                identity
                tiles.padding(.top, 18).padding(.bottom, 26)
                if let issue = BotIssue.of(status: bot.status, reason: bot.statusReason, allStopped: store.botsStopped) {
                    BotIssueCard(issue: issue, busy: busy, primary: store.botsStopped ? {
                        Task { busy = true; await store.resumeAllBots(); busy = false }
                    } : nil)
                    .padding(.bottom, 22)
                }
                BotRowGroup {
                    let waiting = proactive.needsYouCount(bot.id)
                    BotProfileRow(icon: "sun.max.fill", tint: BotRowTint.orange, title: "Today", value: waiting > 0 ? "\(waiting)" : nil) { nav.push(.today) }
                    checkInRow
                    BotProfileRow(icon: "hand.raised.fill", tint: BotRowTint.orange, title: "Autonomy", value: bot.mode.title) { nav.push(.autonomy) }
                    BotProfileRow(icon: "square.grid.2x2.fill", tint: BotRowTint.blue, title: "Apps & folders",
                                  value: "\(bot.policy.allowedApps.count + bot.policy.allowedFolders.count)") { nav.push(.access) }
                }
                .padding(.bottom, 20)
                BotRowGroup {
                    BotProfileRow(icon: "cpu", tint: BotRowTint.indigo, title: "Engine", value: modelLabel) { nav.push(.engine) }
                    BotProfileRow(icon: "bubble.left.and.bubble.right.fill", tint: BotRowTint.green, title: "Channels", value: nil) { nav.push(.channels) }
                    BotProfileRow(icon: "gearshape.fill", tint: BotRowTint.gray, title: "Advanced", value: nil) { nav.push(.advanced) }
                }
            }
            .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 32)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .task(id: bot.id) {
            if store.providers.isEmpty { await store.refreshProviders() }
            await proactive.refresh(bot.id, store: store)
        }
    }

    // MARK: Identity

    private var identity: some View {
        VStack(spacing: 5) {
            BotRoundAvatar(bot: bot, size: 76).padding(.bottom, 6)
            Text(bot.name).font(.system(size: 22, weight: .bold)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
            Text("\(providerLabel) · \(bot.mode.title)").font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
            Button("Edit") { nav.push(.edit) }
                .controlSize(.small)
                .padding(.top, 6)
                .help("Name, face and persona")
                .keyboardShortcut("e", modifiers: .command)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Tiles

    private var tiles: some View {
        HStack(spacing: 10) {
            BotActionTile(title: "Message", icon: "message.fill") { tab = .conversation }
            BotActionTile(title: "Screen", icon: "display") { nav.push(.screen) }
            BotActionTile(title: "Journal", icon: "list.bullet.rectangle.fill") { nav.push(.journal) }
            controlTile
        }
    }

    @ViewBuilder
    private var controlTile: some View {
        switch bot.status {
        case .paused:
            BotActionTile(title: "Resume", icon: "play.fill", disabled: busy || store.botsStopped) {
                act { await store.resumeBot(bot.id) }
            }
            .help(store.botsStopped ? "All bots are stopped: resume them first" : "Let the bot work again")
        case .blocked:
            BotActionTile(title: "Try again", icon: "arrow.clockwise", disabled: busy || store.botsStopped) {
                act { await store.resumeBot(bot.id) }
            }
            .help("Check again and let the bot work")
        case .idle, .working, .waitingApproval:
            BotActionTile(title: "Pause", icon: "pause.fill", disabled: busy) {
                act { await store.pauseBot(bot.id) }
            }
            .help("Stop the bot after its current action, until you resume it")
        default:
            BotActionTile(title: "Pause", icon: "pause.fill", disabled: true) {}
        }
    }

    private func act(_ action: @escaping () async -> String?) {
        busy = true
        Task {
            if let msg = await action() { BotSettingsTab.toastError("Could not change the bot", msg) }
            busy = false
        }
    }

    // MARK: Check in

    /// "Check in on its own": the switch turns proactive on or off; the rest of the row opens its details.
    private var checkInRow: some View {
        let on = proactiveDraft ?? proactive.feed(bot.id)?.proactive.enabled ?? false
        return BotProfileRow(icon: "clock.arrow.circlepath", tint: BotRowTint.indigo, title: BotProfileDest.proactive.title,
                             value: nil, chevron: false, action: { nav.push(.proactive) }) {
            SSwitch(isOn: Binding(get: { on }, set: { setProactive($0) }), label: BotProfileDest.proactive.title)
                .disabled(proactiveDraft != nil)
        }
    }

    private func setProactive(_ on: Bool) {
        proactiveDraft = on
        let id = bot.id
        Task {
            var s = await store.botProactiveSettings(id) ?? BotProactiveSettings()
            s.enabled = on
            if case .failure(let e) = await store.saveBotProactiveSettings(id, s) {
                BotSettingsTab.toastError(on ? "Could not turn on check-ins" : "Could not turn off check-ins", e.message)
            }
            await proactive.refresh(id, store: store)
            proactiveDraft = nil
        }
    }

    // MARK: Labels

    /// "Codex", "Claude", or the native vendor ("Anthropic").
    private var providerLabel: String {
        if bot.engine.isNative {
            let v = bot.engine.vendor ?? "Native"
            return v.prefix(1).uppercased() + v.dropFirst()
        }
        let id = bot.engine.providerInstanceId ?? ""
        if let label = store.providers.first(where: { $0.instanceId == id })?.label { return label }
        return id.isEmpty ? "No engine" : id.prefix(1).uppercased() + id.dropFirst()
    }

    private var modelLabel: String? {
        let model = bot.engine.model ?? ""
        if !bot.engine.isNative,
           let label = store.providers.first(where: { $0.instanceId == bot.engine.providerInstanceId })?.models.first(where: { $0.id == model })?.label {
            return label
        }
        return model.isEmpty ? nil : model
    }
}

// MARK: - Pages

/// A page opened from the profile, in the main column.
struct BotProfilePage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    let dest: BotProfileDest
    @Binding var tab: BotTab
    let onDeleted: () -> Void
    @State private var nav = BotPageNav.shared

    var body: some View {
        switch dest {
        case .today:
            BotTodayTab(store: store, bot: bot, openConversation: { tab = .conversation }, openSettings: { nav.path = [.proactive] })
        case .screen:
            BotScreenTab(store: store, bot: bot)
        case .journal:
            BotJournalTab(store: store, bot: bot)
        case .edit:
            BotEditPage(store: store, bot: bot)
        case .proactive:
            BotFormPage { BotProactiveSettingsSection(store: store, bot: bot) }
        case .autonomy:
            BotAutonomyPage(store: store, bot: bot)
        case .access:
            BotAccessPage(store: store, bot: bot)
        case .engine:
            BotSettingsTab(store: store, bot: bot, onDeleted: onDeleted, parts: [.engine])
        case .channels:
            BotFormPage { BotChannelsSettings(store: store, botId: bot.id) }
        case .advanced:
            BotSettingsTab(store: store, bot: bot, onDeleted: onDeleted, parts: advancedParts)
        }
    }

    /// Workspace, Limits, Approvals, Team (2 bots or more), memory files, scheduled tasks, Delete.
    private var advancedParts: Set<BotSettingsPart> {
        var p: Set<BotSettingsPart> = [.workspace, .limits, .approvals, .memory, .schedules, .delete]
        if store.bots.count >= 2 { p.insert(.team) }
        return p
    }
}

/// A scrolling settings page of the profile, at the profile's width.
struct BotFormPage<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Rows

/// Tints of the row icons, as in System Settings.
enum BotRowTint {
    static let orange = T3.hex(0xFF9F0A)
    static let blue = T3.hex(0x0A84FF)
    static let indigo = T3.hex(0x5E5CE6)
    static let green = T3.hex(0x30D158)
    static let gray = T3.hex(0x8E8E93)
    static let red = T3.hex(0xFF453A)
}

/// A rounded group of rows with thin dividers aligned on the text, as in System Settings.
struct BotRowGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content()) { subs in
                ForEach(Array(subs.enumerated()), id: \.offset) { i, sub in
                    sub
                    if i < subs.count - 1 {
                        Rectangle().fill(T3.fg(scheme).opacity(0.08)).frame(height: 0.5).padding(.leading, 48)
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(T3.fg(scheme).opacity(scheme == .dark ? 0.05 : 0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(T3.fg(scheme).opacity(0.06)))
    }
}

/// Colored rounded-square icon of a row.
struct BotRowIcon: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 24

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A row of the profile: icon, title, value and chevron; the whole row is the button. An optional
/// trailing control (a switch) sits outside the button.
struct BotProfileRow<Trailing: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let value: String?
    var chevron = true
    let action: () -> Void
    @ViewBuilder var trailing: () -> Trailing
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 10) {
            Button(action: action) {
                HStack(spacing: 12) {
                    BotRowIcon(symbol: icon, tint: tint)
                    Text(title).font(.system(size: 13.5)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                    Spacer(minLength: 8)
                    if let value {
                        Text(value).font(.system(size: 13.5)).foregroundStyle(T3.textMuted(scheme)).lineLimit(1)
                    }
                    if chevron {
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([title, value].compactMap { $0 }.joined(separator: ", "))
            trailing()
        }
        .padding(.horizontal, 12)
        .background(T3.fg(scheme).opacity(hover ? 0.045 : 0))
        .onHover { hover = $0 }
    }
}

extension BotProfileRow where Trailing == EmptyView {
    init(icon: String, tint: Color, title: String, value: String?, chevron: Bool = true, action: @escaping () -> Void) {
        self.init(icon: icon, tint: tint, title: title, value: value, chevron: chevron, action: action, trailing: { EmptyView() })
    }
}

/// An action tile under the profile's header.
struct BotActionTile: View {
    let title: String
    let icon: String
    var disabled = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium)).frame(height: 20)
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(T3.accent(scheme))
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(T3.fg(scheme).opacity(hover && !disabled ? 0.09 : (scheme == .dark ? 0.05 : 0.035))))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(T3.fg(scheme).opacity(0.06)))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { hover = $0 }
        .accessibilityLabel(title)
    }
}

// MARK: - Edit

/// Name, face and persona, saved as you go: name and face on Return and when the field is left,
/// the persona a moment after you stop typing and when the page closes. No Save button.
struct BotEditPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var name = ""
    @State private var avatar = ""
    @State private var persona = ""
    @State private var personaSave: Task<Void, Never>?
    @FocusState private var focus: Field?

    private enum Field: Hashable { case name, avatar }

    var body: some View {
        BotFormPage {
            VStack(spacing: 8) {
                BotRoundAvatar(bot: previewBot, size: 76)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 18)
            SSection("Bot") {
                SRow("Name") {
                    STextField(placeholder: "Name", text: $name, width: 260, onCommit: saveName)
                        .focused($focus, equals: .name)
                        .accessibilityLabel("Name")
                }
                SRow("Avatar") {
                    STextField(placeholder: "Emoji", text: $avatar, width: 80, onCommit: saveAvatar)
                        .focused($focus, equals: .avatar)
                        .accessibilityLabel("Avatar emoji")
                }
            }
            SSection("Persona") {
                SBlock {
                    STextArea(placeholder: "You are a careful assistant who…", text: $persona, height: 220, label: "Persona")
                }
            }
        }
        .task(id: bot.id) {
            name = bot.name
            avatar = bot.avatar
            persona = bot.persona
        }
        .onChange(of: focus) { old, _ in
            if old == .name { saveName() }
            if old == .avatar { saveAvatar() }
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
        Task { _ = await BotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}

// MARK: - Autonomy

/// Supervised, Auto or Full access, each with one line. Full access asks first.
struct BotAutonomyPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var confirmFullAccess = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        BotFormPage {
            BotRowGroup {
                ForEach(BotMode.allCases, id: \.wire) { mode in
                    choice(mode)
                }
            }
        }
        .alert(BotMode.fullAccessTitle(bot.name), isPresented: $confirmFullAccess) {
            Button("Cancel", role: .cancel) {}
            Button(BotMode.fullAccessButton, role: .destructive) { apply(.fullAccess) }
        } message: {
            Text(BotMode.fullAccessMessage)
        }
    }

    private func choice(_ mode: BotMode) -> some View {
        let selected = bot.mode == mode
        return Button { pick(mode) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.title).font(.system(size: 13.5, weight: .medium)).foregroundStyle(T3.fg(scheme))
                    Text(mode.settingsDetail).font(.system(size: 12)).foregroundStyle(T3.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(T3.accent(scheme)).opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func pick(_ mode: BotMode) {
        guard mode != bot.mode else { return }
        if mode == .fullAccess { confirmFullAccess = true } else { apply(mode) }
    }

    private func apply(_ mode: BotMode) {
        let id = bot.id
        Task { _ = await BotSettingsWriter.shared(for: id).apply(.mode(mode), to: id, store: store) }
    }
}

// MARK: - Apps & folders

/// Allowed apps with their real name and icon (bundle ID below), allowed folders; a minus button
/// on hover removes one. Apps are added from the open apps, an Applications pick or a bundle ID;
/// folders from an open panel or a typed path.
struct BotAccessPage: View {
    @Bindable var store: FondationStoreViewModel
    let bot: Bot
    @State private var newApp = ""
    @State private var newFolder = ""
    @State private var openApps: [(id: String, name: String)] = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        BotFormPage {
            header("Apps")
            BotRowGroup {
                if bot.policy.allowedApps.isEmpty { empty("No apps yet") }
                ForEach(bot.policy.allowedApps, id: \.self) { id in
                    BotAccessRow(title: MacBotApps.name(id), subtitle: id,
                                 warning: MacBotApps.isInstalled(id) ? nil : "Not installed on this Mac") {
                        MacBotAppTile(bundleId: id, size: 28)
                    } remove: { apply(.removeApp(id)) }
                }
                addAppRow
            }
            .padding(.bottom, 22)
            header("Folders")
            BotRowGroup {
                if bot.policy.allowedFolders.isEmpty { empty("No folders yet") }
                ForEach(bot.policy.allowedFolders, id: \.self) { path in
                    BotAccessRow(title: Self.folderName(path), subtitle: path, warning: nil) {
                        Image(nsImage: Self.folderIcon(path))
                            .resizable().frame(width: 28, height: 28).accessibilityHidden(true)
                    } remove: { apply(.removeFolder(path)) }
                }
                addFolderRow
            }
        }
        .task(id: bot.id) { openApps = BotSettingsTab.runningApps() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            openApps = BotSettingsTab.runningApps()
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(T3.textMuted(scheme))
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).padding(.horizontal, 12)
    }

    private var addAppRow: some View {
        HStack(spacing: 7) {
            STextField(placeholder: "Bundle ID, like com.apple.Notes", text: $newApp, width: nil, height: 28) { addApp(newApp) }
                .accessibilityLabel("Bundle ID to allow")
            SSmallButton("Add", icon: "plus") { addApp(newApp) }
                .disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Add app")
            Menu {
                let open = openApps.filter { !bot.policy.allowedApps.contains($0.id) }
                if open.isEmpty { Text("No other app is open") }
                ForEach(open, id: \.id) { app in
                    Button(app.name) { addApp(app.id) }
                }
                Divider()
                Button("Choose an App…") { chooseApp() }
            } label: {
                SDropdownLabel(text: "Add an open app", width: 180)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Add an open app")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var addFolderRow: some View {
        HStack(spacing: 7) {
            STextField(placeholder: "~/Documents/Invoices", text: $newFolder, width: nil, height: 28) { addFolder(newFolder) }
                .accessibilityLabel("Folder to allow")
            SSmallButton("Add", icon: "plus") { addFolder(newFolder) }
                .disabled(newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Add folder")
            SSmallButton("Choose…", icon: "folder") { chooseFolder() }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    /// The folder's own icon when it exists on this Mac, else the generic folder.
    static func folderIcon(_ path: String) -> NSImage {
        let key = BotSettingsTab.folderKey(path)
        var dir: ObjCBool = false
        if FileManager.default.fileExists(atPath: key, isDirectory: &dir), dir.boolValue {
            return NSWorkspace.shared.icon(forFile: key)
        }
        return NSWorkspace.shared.icon(for: .folder)
    }

    static func folderName(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? path
    }

    private func addApp(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        guard !bot.policy.allowedApps.contains(id) else { return }
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) == nil {
            _ = ToastCenter.shared.show(.warning, "No app with this bundle ID is installed",
                                        description: "\(id) is allowed anyway, in case you install it later.")
        }
        apply(.addApp(id))
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier { addApp(id) }
    }

    /// Adds a folder once: `~/X` and `/Users/<u>/X` are the same folder. The whole disk and the
    /// whole home folder are refused.
    private func addFolder(_ raw: String) {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let key = BotSettingsTab.folderKey(path)
        if BotSettingsTab.isTooBroad(key) {
            BotSettingsTab.toastError("Choose a folder inside your home folder", "A bot cannot be allowed the whole disk or your whole home folder.")
            return
        }
        newFolder = ""
        guard !bot.policy.allowedFolders.contains(where: { BotSettingsTab.folderKey($0) == key }) else { return }
        apply(.addFolder(path))
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Allow"
        panel.message = "Choose a folder inside your home folder."
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url { addFolder(url.path) }
    }

    private func apply(_ change: BotSettingsChange) {
        let id = bot.id
        Task { _ = await BotSettingsWriter.shared(for: id).apply(change, to: id, store: store) }
    }
}

/// An allowed app or folder: icon, name, bundle ID or path below, a remove button on hover.
struct BotAccessRow<Icon: View>: View {
    let title: String
    let subtitle: String
    let warning: String?
    @ViewBuilder var icon: () -> Icon
    let remove: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 12) {
            icon()
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13.5)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                HStack(spacing: 4) {
                    Text(subtitle).lineLimit(1).truncationMode(.middle)
                    if let warning { Text("· \(warning)") }
                }
                .font(.system(size: 11.5)).foregroundStyle(T3.textMuted(scheme))
            }
            Spacer(minLength: 8)
            Button(action: remove) {
                Image(systemName: "minus.circle.fill").font(.system(size: 15))
                    .foregroundStyle(hover ? AnyShapeStyle(BotRowTint.red) : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.plain)
            .opacity(hover ? 1 : 0.5)
            .help("Remove \(title)")
            .accessibilityLabel("Remove \(title)")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(T3.fg(scheme).opacity(hover ? 0.035 : 0))
        .onHover { hover = $0 }
        .contextMenu { Button("Remove", role: .destructive, action: remove) }
        .accessibilityElement(children: .combine)
    }
}
