import AppKit
import FondationKit
import SwiftUI

/// A bots request for the main window: from the menu bar, Settings, File > New Bot… or the
/// sidebar. Held until a main window's `BotsSheetHost` takes it, so it also works when the
/// request has to open a new main window first.
enum BotsRoute: Equatable {
    case newBot
    case permissions
    case openBot(String)
}

@MainActor @Observable
final class BotsRouter {
    static let shared = BotsRouter()
    /// Scene id of the app's main `WindowGroup`.
    static let mainWindowId = "main"
    private(set) var pending: BotsRoute?

    private init() {}

    /// Called by the main window that handles it; later callers get nil.
    func take() -> BotsRoute? {
        defer { pending = nil }
        return pending
    }

    /// Brings a main window forward (opening one when none is left) and leaves `route` for it.
    /// `openWindow` comes from the caller's environment.
    func request(_ route: BotsRoute?, openWindow: OpenWindowAction) {
        pending = route
        NSApp.activate()
        if let w = Self.mainWindow() {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: Self.mainWindowId)
        }
    }

    /// An open main window (not a Surface pop-out or Settings): SwiftUI names its windows after
    /// the scene id. The key window first, then a visible or minimized one; a closed window that
    /// AppKit still lists does not count.
    static func mainWindow() -> NSWindow? {
        let mains = NSApp.windows.filter { $0.identifier?.rawValue.hasPrefix(mainWindowId) == true }
        return mains.first(where: \.isKeyWindow) ?? mains.first { $0.isVisible || $0.isMiniaturized }
    }
}

/// Sheets of the bots flow, shown one at a time in the main window.
enum BotsSheetStep: Identifiable, Equatable {
    /// The helper's permissions; `thenNewBot`: "Continue" goes on to the New bot sheet.
    case permissions(thenNewBot: Bool)
    case newBot
    var id: String {
        switch self {
        case .permissions(let next): "permissions-\(next)"
        case .newBot: "new-bot"
        }
    }
}

/// Hosts the New bot and permissions sheets on the main window's root view and handles
/// `BotsRouter` requests. Before the first bot, the permissions sheet comes first when the helper
/// reports a missing permission or does not answer. Starts the helper once a bot exists.
struct BotsSheetHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    let openBot: (String) -> Void
    @State private var step: BotsSheetStep?
    @State private var router = BotsRouter.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: $step) { s in
                switch s {
                case .permissions(let next):
                    BotPermissionsSheet(store: store, continueTitle: next ? "Continue" : "Done") {
                        step = next ? .newBot : nil
                    } onCancel: { step = nil }
                case .newBot:
                    NewBotSheet(store: store) { bot in
                        step = nil
                        openBot(bot.id)
                    } onCancel: { step = nil }
                }
            }
            .onChange(of: router.pending, initial: true) { _, _ in
                guard let route = router.take() else { return }
                switch route {
                case .newBot: Task { await beginNewBot() }
                case .permissions: if step == nil { step = .permissions(thenNewBot: false) }
                case .openBot(let id): openBot(id)
                }
            }
            .onChange(of: store.bots.isEmpty, initial: true) { _, empty in
                if !empty { ComputerHelperLauncher.launchIfBundled() }
            }
            .task {
                // Captures: FONDATION_BOTS_SHEET=new|permissions|first.
                guard let which = ProcessInfo.processInfo.environment["FONDATION_BOTS_SHEET"] else { return }
                try? await Task.sleep(for: .seconds(2))
                switch which {
                case "new": step = .newBot
                case "permissions": step = .permissions(thenNewBot: true)
                case "first": await beginNewBot()
                default: break
                }
            }
    }

    private func beginNewBot() async {
        guard step == nil else { return }
        // The first bot needs the helper: start it now rather than at its first action.
        ComputerHelperLauncher.launchIfBundled()
        if store.bots.isEmpty, BotPermissionRow.needsSetup(await store.botHelperStatus()) {
            step = .permissions(thenNewBot: true)
        } else {
            step = .newBot
        }
    }
}

extension View {
    func botsSheetHost(store: FondationStoreViewModel, openBot: @escaping (String) -> Void) -> some View {
        modifier(BotsSheetHost(store: store, openBot: openBot))
    }
}

extension BotMode {
    /// One line under the mode picker (New bot sheet and the bot's Settings tab).
    var settingsDetail: String {
        switch self {
        case .supervised: "Every action that changes something waits for your OK."
        case .auto: "Acts alone inside its allowed apps and folders, asks for anything else."
        case .fullAccess: "Acts without asking, even outside its lists. Turns started by a webhook still ask."
        case .unknown: ""
        }
    }

    /// Short labels shown in the mode picker's menu.
    static let pickerDetails: [String: String] = [
        BotMode.supervised.wire: "Asks for your OK before each action",
        BotMode.auto.wire: "Acts alone in its allowed apps and folders",
        BotMode.fullAccess.wire: "Acts without asking",
    ]

    /// Confirmation shown before a bot gets Full access, at creation or later.
    static func fullAccessTitle(_ name: String) -> String { "Give \(name) full access?" }
    static let fullAccessMessage = "It acts without asking, even outside its allowed apps and folders. Turns started by a webhook still ask."
    static let fullAccessButton = "Give full access"
}

/// "New bot" (SPEC 8.1): a template prefills persona, mode and allowed apps; name, avatar and
/// engine (a provider and its model, or a native API with its vendor, model and key) are picked
/// here. The daemon fills in what the request leaves out.
struct NewBotSheet: View {
    @Bindable var store: FondationStoreViewModel
    let onCreated: (Bot) -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme

    @State private var template: BotTemplate = .assistant
    @State private var name = ""
    @State private var avatar = ""
    @State private var engine = BotEngineDTO(kind: "")
    /// Refusal of the last Create shown under an engine field (`engineField`); any other goes to
    /// `error`.
    @State private var refusal: BotsAPIError?
    @State private var persona = BotTemplate.assistant.presetPersona
    @State private var mode: BotMode = BotTemplate.assistant.presetMode
    @State private var creating = false
    @State private var error: String?
    @State private var confirmFullAccess = false
    /// Proactive on create: on for the templates that come proactive (SPEC 13.1).
    @State private var proactiveOn = BotProactiveSettings.template(.assistant) != nil

    static let maxNameChars = 64

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canCreate: Bool {
        !creating && !trimmedName.isEmpty && trimmedName.count <= Self.maxNameChars && Self.engineIsComplete(engine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New bot").font(.system(size: 16, weight: .semibold))
                Text("A bot works on this Mac with its own thread, memory and journal. Pick a template to start from.")
                    .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            templateGrid
            HStack(alignment: .top, spacing: 12) {
                field("Name") {
                    STextField(placeholder: placeholderName, text: $name, width: nil)
                        .accessibilityLabel("Bot name")
                }
                field("Avatar") {
                    STextField(placeholder: "Emoji", text: $avatar, width: 72)
                        .accessibilityLabel("Avatar emoji")
                }
            }
            BotEngineSection(store: store, engine: $engine, style: .sheet, refusal: refusal)
            field("Mode") {
                HStack(spacing: 10) {
                    SPicker(value: Binding(get: { mode.wire }, set: { mode = BotMode(wire: $0) }),
                            options: BotMode.allCases.map { ($0.wire, $0.title) }, width: 160, label: "Mode",
                            details: BotMode.pickerDetails)
                    Text(mode.settingsDetail).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            field("Persona") {
                STextArea(placeholder: "Who the bot is and how it works.", text: $persona, height: 84, label: "Persona")
            }
            proactiveField
            field("Allowed apps") {
                if template.presetApps.isEmpty {
                    Text("None yet. Add apps in the bot's settings once it exists.")
                        .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    ForgeFlowLayout(spacing: 6) {
                        ForEach(template.presetApps, id: \.self) { id in
                            Text(BotSettingsTab.appName(id))
                                .font(SFont.ui(12.5)).foregroundStyle(SettingsColors.strong(scheme))
                                .padding(.horizontal, 8).frame(height: 22)
                                .background(Capsule().fill(SettingsColors.strong(scheme).opacity(0.06)))
                                .help(id)
                        }
                    }
                }
            }
            if let error {
                Text(error).font(SFont.ui(12.5)).foregroundStyle(T3.removed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                SButton("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                SButton(creating ? "Creating…" : "Create bot", prominent: true) { create() }
                    .disabled(!canCreate)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear(perform: pickDefaultEngine)
        // Providers can arrive after the sheet opens.
        .onChange(of: store.providers.map(\.instanceId)) { _, _ in pickDefaultEngine() }
        // A new pick answers the refusal it was shown for.
        .onChange(of: engine) { _, _ in refusal = nil }
        .alert(BotMode.fullAccessTitle(trimmedName.isEmpty ? "this bot" : trimmedName), isPresented: $confirmFullAccess) {
            Button("Cancel", role: .cancel) {}
            Button(BotMode.fullAccessButton, role: .destructive) { create(confirmed: true) }
        } message: {
            Text(BotMode.fullAccessMessage)
        }
        .onChange(of: template) { old, new in
            // A persona the user has not touched follows the template.
            if persona == old.presetPersona { persona = new.presetPersona }
            if mode == old.presetMode { mode = new.presetMode }
            proactiveOn = BotProactiveSettings.template(new) != nil
        }
    }

    // MARK: Proactive

    private var proactiveSettings: BotProactiveSettings {
        var s = BotProactiveSettings.template(template) ?? BotProactiveSettings()
        s.enabled = proactiveOn
        return s
    }

    private var proactiveField: some View {
        HStack(alignment: .center, spacing: 12) {
            TodayTile(symbol: BotProactiveStyle.sparkle, tint: BotProactiveStyle.pink, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("Proactive").font(SFont.ui(13, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Text(proactiveOn ? Self.proactiveSummary(proactiveSettings) : "Off. The bot only answers what it receives.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            SSwitch(isOn: $proactiveOn.animation(.spring(response: 0.3, dampingFraction: 0.9)), label: "Proactive")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(proactiveOn ? BotProactiveStyle.pink.opacity(scheme == .dark ? 0.08 : 0.05) : SettingsColors.strong(scheme).opacity(0.02)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .stroke(proactiveOn ? BotProactiveStyle.pink.opacity(0.3) : SettingsColors.cardBorder(scheme), lineWidth: 1))
    }

    /// "Checks in every 30 min · Mail & Calendar, Unanswered messages · morning briefing at 08:00".
    static func proactiveSummary(_ s: BotProactiveSettings) -> String {
        var parts = ["Checks in \(BotProactiveSettingsSection.intervalText(s.heartbeatMinutes))"]
        if !s.sources.isEmpty { parts.append(s.sources.map(\.label).joined(separator: ", ")) }
        if s.briefings.morning.enabled { parts.append("morning briefing at \(s.briefings.morning.time)") }
        if s.briefings.evening.enabled { parts.append("evening briefing at \(s.briefings.evening.time)") }
        if s.quietHours.enabled { parts.append("quiet \(s.quietHours.label)") }
        return parts.joined(separator: " · ")
    }

    // MARK: Templates

    private var templateGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(BotTemplate.allCases, id: \.self) { t in
                Button { template = t } label: { templateCard(t) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(t.title) template")
                    .accessibilityAddTraits(t == template ? .isSelected : [])
            }
        }
    }

    private func templateCard(_ t: BotTemplate) -> some View {
        let selected = t == template
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: Self.templateSymbol(t)).font(.system(size: 12, weight: .medium))
                Text(t.title).font(SFont.ui(13.5, .semibold))
                Spacer(minLength: 0)
                if BotProactiveSettings.template(t) != nil {
                    Image(systemName: BotProactiveStyle.sparkle).font(.system(size: 9, weight: .bold))
                        .foregroundStyle(BotProactiveStyle.pink)
                        .help("Proactive")
                }
                if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(T3.accent(scheme)) }
            }
            .foregroundStyle(SettingsColors.strong(scheme))
            Text(Self.templateSummary(t)).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                .lineLimit(2, reservesSpace: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(SettingsColors.strong(scheme).opacity(selected ? 0.06 : 0.02)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .stroke(selected ? T3.accent(scheme) : SettingsColors.cardBorder(scheme), lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
    }

    static func templateSymbol(_ t: BotTemplate) -> String {
        switch t {
        case .assistant: "person.crop.circle"
        case .opsNight: "moon"
        case .appOperator: "cursorarrow.click"
        case .empty, .unknown: "square.dashed"
        }
    }

    static func templateSummary(_ t: BotTemplate) -> String {
        let apps = t.presetApps.map(BotSettingsTab.appName)
        switch t {
        case .empty, .unknown: return "Start from scratch. Supervised, no apps."
        default:
            return "\(t.presetMode.title). " + (apps.isEmpty ? "No apps yet." : apps.joined(separator: ", ") + ".")
        }
    }

    private var placeholderName: String {
        switch template {
        case .assistant: "Inbox Helper"
        case .opsNight: "Night Ops"
        case .appOperator: "App Pilot"
        case .empty, .unknown: "My bot"
        }
    }

    // MARK: Engine

    /// A provider with a model, or a native engine with vendor, model and key name.
    static func engineIsComplete(_ e: BotEngineDTO) -> Bool {
        if e.isNative {
            return !(e.vendor ?? "").isEmpty && !(e.model ?? "").isEmpty && !(e.secretId ?? "").isEmpty
        }
        return e.kind == "provider" && !(e.providerInstanceId ?? "").isEmpty && !(e.model ?? "").isEmpty
    }

    /// The first available provider and its default model, until the user picks something.
    private func pickDefaultEngine() {
        guard engine.kind.isEmpty else { return }
        guard let p = store.providers.first(where: { $0.available }) ?? store.providers.first else { return }
        engine = .provider(p.instanceId, model: p.defaultModel ?? p.models.first?.id ?? "")
    }

    // MARK: Create

    /// A Full access bot is created only after the same confirmation as in its Settings tab.
    private func create(confirmed: Bool = false) {
        guard canCreate else { return }
        if mode == .fullAccess && !confirmed {
            confirmFullAccess = true
            return
        }
        creating = true
        error = nil
        refusal = nil
        let custom = persona == template.presetPersona ? nil : persona
        let pickedMode = mode == template.presetMode ? nil : mode
        let emoji = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let result = await store.createBot(name: trimmedName, avatar: emoji, template: template,
                                               engine: engine, persona: custom, mode: pickedMode)
            switch result {
            case .success(let bot):
                // The daemon applied the template's proactive settings; a changed switch is saved
                // over them before the page opens.
                if proactiveOn != (BotProactiveSettings.template(template) != nil) {
                    _ = await store.saveBotProactiveSettings(bot.id, proactiveSettings)
                }
                creating = false
                onCreated(bot)
            case .failure(let e) where e.engineField(nativeEngine: engine.isNative) != nil:
                creating = false
                // Shown under its field (model, key...), not at the bottom.
                refusal = e
            case .failure(let e):
                creating = false
                // Any other refusal, the API token one included, at the bottom (I6).
                error = e.status == 0 ? "The daemon did not answer. Try again." : e.displayMessage
            }
        }
    }

    @ViewBuilder
    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            content()
        }
    }
}
