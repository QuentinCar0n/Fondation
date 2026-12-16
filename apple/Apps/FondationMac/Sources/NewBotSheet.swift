import AppKit
import FondationKit
import SwiftUI

extension Notification.Name {
    /// Opens the New bot sheet in the main window (sidebar "+", File menu, menu bar, Settings).
    static let fondationNewBot = Notification.Name("fondation.bots.newBot")
    /// Opens a bot's page; `object` is the bot id (menu bar rows).
    static let fondationOpenBot = Notification.Name("fondation.bots.openBot")
    /// Opens the helper permissions sheet (Settings > Bots).
    static let fondationBotPermissions = Notification.Name("fondation.bots.permissions")
}

/// Brings the main window forward (menu bar and Settings entries), then posts `name` if any.
@MainActor
func postToMainWindow(_ name: Notification.Name? = nil, object: Any? = nil) {
    NSApp.activate()
    if let w = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) ?? NSApp.windows.first(where: { $0.canBecomeMain }) {
        if w.isMiniaturized { w.deminiaturize(nil) }
        w.makeKeyAndOrderFront(nil)
    }
    if let name { NotificationCenter.default.post(name: name, object: object) }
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

/// Hosts the New bot and permissions sheets on the root view and listens for the notifications
/// above. Before the first bot, the permissions sheet comes first when the helper reports a
/// missing permission or does not answer.
struct BotsSheetHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    let openBot: (String) -> Void
    @State private var step: BotsSheetStep?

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
            .onReceive(NotificationCenter.default.publisher(for: .fondationNewBot)) { _ in
                Task { await beginNewBot() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .fondationOpenBot)) { note in
                if let id = note.object as? String { openBot(id) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .fondationBotPermissions)) { _ in
                step = .permissions(thenNewBot: false)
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

/// "New bot" (SPEC 8.1): a template prefills persona, mode and allowed apps; name, avatar,
/// provider and model are picked here. The daemon fills in what the request leaves out.
struct NewBotSheet: View {
    @Bindable var store: FondationStoreViewModel
    let onCreated: (Bot) -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme

    @State private var template: BotTemplate = .assistant
    @State private var name = ""
    @State private var avatar = ""
    @State private var providerId = ""
    @State private var model = ""
    @State private var persona = BotTemplate.assistant.presetPersona
    @State private var mode: BotMode = BotTemplate.assistant.presetMode
    @State private var creating = false
    @State private var error: String?

    static let maxNameChars = 64

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canCreate: Bool {
        !creating && !trimmedName.isEmpty && trimmedName.count <= Self.maxNameChars && !providerId.isEmpty && !model.isEmpty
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
            HStack(alignment: .top, spacing: 12) {
                field("Provider") {
                    SPicker(value: Binding(get: { providerId }, set: setProvider), options: providerOptions, width: 220, label: "Provider")
                }
                field("Model") {
                    SPicker(value: $model, options: modelOptions, width: 220, label: "Model")
                }
            }
            field("Mode") {
                HStack(spacing: 10) {
                    SPicker(value: Binding(get: { mode.wire }, set: { mode = BotMode(wire: $0) }),
                            options: BotMode.allCases.map { ($0.wire, $0.title) }, width: 160, label: "Mode")
                    Text(Self.modeHint(mode)).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            field("Persona") {
                STextArea(placeholder: "Who the bot is and how it works.", text: $persona, height: 84, label: "Persona")
            }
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
        .onChange(of: template) { old, new in
            // A persona the user has not touched follows the template.
            if persona == old.presetPersona { persona = new.presetPersona }
            if mode == old.presetMode { mode = new.presetMode }
        }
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

    static func modeHint(_ m: BotMode) -> String {
        switch m {
        case .supervised: "Asks before every action."
        case .auto: "Acts in its allowed apps, asks for the rest."
        case .fullAccess: "Acts without asking."
        case .unknown: ""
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

    private var providerOptions: [(String, String)] {
        let opts = store.providers.map { ($0.instanceId, $0.label) }
        return opts.isEmpty ? [("", "No providers available")] : opts
    }

    private var modelOptions: [(String, String)] {
        let provider = store.providers.first { $0.instanceId == providerId }
        let opts = (provider?.models ?? []).map { ($0.id, $0.label) }
        return opts.isEmpty ? [("", "No models available")] : opts
    }

    private func pickDefaultEngine() {
        guard providerId.isEmpty else { return }
        let p = store.providers.first { $0.available } ?? store.providers.first
        if let p { setProvider(p.instanceId) }
    }

    private func setProvider(_ id: String) {
        guard let p = store.providers.first(where: { $0.instanceId == id }) else { return }
        providerId = id
        model = p.defaultModel ?? p.models.first?.id ?? ""
    }

    // MARK: Create

    private func create() {
        guard canCreate else { return }
        creating = true
        error = nil
        let custom = persona == template.presetPersona ? nil : persona
        let pickedMode = mode == template.presetMode ? nil : mode
        let emoji = avatar.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let result = await store.createBot(name: trimmedName, avatar: emoji, template: template,
                                               engine: .provider(providerId, model: model), persona: custom, mode: pickedMode)
            creating = false
            switch result {
            case .success(let bot): onCreated(bot)
            case .failure(let e): error = e.status == 0 ? "The daemon did not answer. Try again." : e.message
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
