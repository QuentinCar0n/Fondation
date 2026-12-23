import AppKit
import FondationKit
import SwiftUI

/// "New bot" ([BOT-8], SPEC 8.1) in one sheet: 0 the helper's permissions (only when one is
/// missing before the first bot), 1 Choose a starting point, 2 Make it yours, then 3 Reach it
/// from (Telegram, iMessage; optional, "Skip"). A template prefills persona, mode, allowed apps
/// and proactive settings; the daemon fills in what the request leaves out. Apps changed here are
/// saved right after the bot exists.
struct NewBotSheet: View {
    enum Step: Hashable { case permissions, start, personalize, channels }

    @Bindable var store: FondationStoreViewModel
    var startsWithPermissions = false
    /// Called once the user leaves the last step; the bot already exists.
    let onCreated: (Bot) -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme

    @State private var step: Step
    @State private var created: Bot?
    @State private var template: BotTemplate = .assistant
    @State private var name = ""
    @State private var avatar = ""
    @State private var engine = BotEngineDTO(kind: "")
    /// Refusal of the last Create shown under an engine field (`engineField`); any other goes to
    /// `error`.
    @State private var refusal: BotsAPIError?
    @State private var persona = BotTemplate.assistant.presetPersona
    @State private var mode: BotMode = BotTemplate.assistant.presetMode
    @State private var apps: [String] = BotTemplate.assistant.presetApps
    @State private var creating = false
    @State private var error: String?
    @State private var confirmFullAccess = false
    @State private var showsEngine = false
    @State private var showsPersona = false
    /// Proactive on create: on for the templates that come proactive (SPEC 13.1).
    @State private var proactiveOn = BotProactiveSettings.template(.assistant) != nil
    @State private var openApps: [(id: String, name: String)] = []

    static let maxNameChars = 64

    init(store: FondationStoreViewModel, startsWithPermissions: Bool = false,
         onCreated: @escaping (Bot) -> Void, onCancel: @escaping () -> Void) {
        self.store = store
        self.startsWithPermissions = startsWithPermissions
        self.onCreated = onCreated
        self.onCancel = onCancel
        _step = State(initialValue: startsWithPermissions ? .permissions : .start)
    }

    private var steps: [Step] { startsWithPermissions ? [.permissions, .start, .personalize, .channels] : [.start, .personalize, .channels] }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The typed name, else the template's.
    private var finalName: String { trimmedName.isEmpty ? BotCreationText.suggestedName(template) : trimmedName }
    private var canCreate: Bool {
        !creating && finalName.count <= Self.maxNameChars && Self.engineIsComplete(engine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BotCreationStepDots(count: steps.count, current: steps.firstIndex(of: step) ?? 0)
                .frame(maxWidth: .infinity)
                .padding(.top, 14)
            Group {
                switch step {
                case .permissions:
                    BotPermissionsSheet(store: store, continueTitle: "Continue") { go(.start) } onCancel: { onCancel() }
                        .frame(maxWidth: .infinity)
                case .start: startStep
                case .personalize: personalizeStep
                case .channels: channelsStep
                }
            }
            .transition(.opacity)
        }
        .frame(width: 560)
        .onAppear(perform: pickDefaultEngine)
        // Providers can arrive after the sheet opens.
        .onChange(of: store.providers.map(\.instanceId)) { _, _ in pickDefaultEngine() }
        // A new pick answers the refusal it was shown for.
        .onChange(of: engine) { _, _ in refusal = nil }
        .alert(BotMode.fullAccessTitle(finalName), isPresented: $confirmFullAccess) {
            Button("Cancel", role: .cancel) {}
            Button(BotMode.fullAccessButton, role: .destructive) { create(confirmed: true) }
        } message: {
            Text(BotMode.fullAccessMessage)
        }
        .onChange(of: template) { old, new in
            // What the user has not touched follows the template.
            if persona == old.presetPersona { persona = new.presetPersona }
            if mode == old.presetMode { mode = new.presetMode }
            if apps == old.presetApps { apps = new.presetApps }
            proactiveOn = BotProactiveSettings.template(new) != nil
        }
    }

    private func go(_ next: Step) {
        withAnimation(.snappy(duration: 0.28)) { step = next }
    }

    // MARK: 1 Choose a starting point

    private var startStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            header(BotCreationText.startTitle,
                   "A bot works on this Mac with its own chat, memory and journal.")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(BotTemplate.allCases, id: \.self) { t in
                    Button { template = t } label: { NewBotTemplateCard(template: t, selected: t == template) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(t.title): \(BotCreationText.sentence(t))")
                        .accessibilityAddTraits(t == template ? .isSelected : [])
                }
            }
            HStack {
                Spacer()
                SButton("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                SButton("Continue", prominent: true) { go(.personalize) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    // MARK: 2 Make it yours

    private var personalizeStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(BotCreationText.personalizeTitle, "\(template.title). Change anything now or later in its settings.")
                .padding([.horizontal, .top], 20).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 12) {
                        field("Name") {
                            STextField(placeholder: BotCreationText.suggestedName(template), text: $name, width: nil)
                                .accessibilityLabel("Bot name")
                        }
                        field("Emoji") {
                            STextField(placeholder: "🙂", text: $avatar, width: 72)
                                .accessibilityLabel("Avatar emoji")
                        }
                    }
                    engineField
                    field("Permissions") {
                        VStack(spacing: 6) {
                            ForEach(BotMode.allCases, id: \.wire) { m in
                                NewBotRadioCard(title: BotMode.sentence(m), detail: m.settingsDetail, selected: mode == m) { mode = m }
                            }
                        }
                    }
                    field("Can use") {
                        NewBotAppChips(apps: $apps, openApps: openApps)
                    }
                    checksInField
                    personaField
                }
                .padding(.horizontal, 20).padding(.bottom, 12)
            }
            .frame(height: 430)
            VStack(alignment: .leading, spacing: 10) {
                if let error {
                    Text(error).font(SFont.ui(12.5)).foregroundStyle(FStyle.removed)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    SButton("Back") { go(.start) }
                    Spacer()
                    SButton("Cancel") { onCancel() }
                        .keyboardShortcut(.cancelAction)
                    SButton(creating ? "Creating…" : BotCreationText.createTitle(name: finalName), prominent: true) { create() }
                        .disabled(!canCreate)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
        .onAppear { openApps = BotSettingsTab.runningApps() }
    }

    /// "Engine  Claude · Opus 5.5  Change": the full picker only on demand, or when a pick is
    /// missing or was refused.
    private var engineField: some View {
        let summary = BotCreationText.engineSummary(engine, providers: store.providers)
        let open = showsEngine || summary == nil || refusal != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Engine").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                Text(summary ?? "Choose an engine").font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                    .lineLimit(1)
                Spacer()
                if summary != nil, refusal == nil {
                    SSmallButton(showsEngine ? "Done" : "Change") {
                        withAnimation(.snappy(duration: 0.28)) { showsEngine.toggle() }
                    }
                    .accessibilityLabel(showsEngine ? "Close engine choice" : "Change engine")
                }
            }
            if open {
                BotEngineSection(store: store, engine: $engine, style: .sheet, refusal: refusal)
            }
        }
    }

    private var proactiveSettings: BotProactiveSettings {
        var s = BotProactiveSettings.template(template) ?? BotProactiveSettings()
        s.enabled = proactiveOn
        return s
    }

    private var checksInField: some View {
        HStack(alignment: .center, spacing: 12) {
            TodayTile(symbol: BotProactiveStyle.sparkle, tint: DataHue.accent.mark(scheme), size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("Checks in").font(SFont.ui(13, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                Text(proactiveOn ? BotProactiveText.summary(proactiveSettings) : "Off. The bot only answers what it receives.")
                    .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            SSwitch(isOn: $proactiveOn.animation(.spring(response: 0.3, dampingFraction: 0.9)), label: "Checks in")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(SettingsColors.strong(scheme).opacity(proactiveOn ? 0.05 : 0.02)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(SettingsColors.cardBorder(scheme), lineWidth: 1))
    }

    private var personaField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.28)) { showsPersona.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showsPersona ? 90 : 0))
                    Text("Customize persona").font(SFont.ui(13, .medium))
                    if persona != template.presetPersona {
                        Text("Edited").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                }
                .foregroundStyle(SettingsColors.strong(scheme))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsPersona ? "Expanded" : "Collapsed")
            if showsPersona {
                STextArea(placeholder: "Who the bot is and how it works.", text: $persona, height: 96, label: "Persona")
            }
        }
    }

    // MARK: 3 Reach it from

    @ViewBuilder
    private var channelsStep: some View {
        if let bot = created {
            VStack(alignment: .leading, spacing: 0) {
                header(BotCreationText.channelsTitle, "\(bot.name) is ready. " + BotCreationText.channelsSubtitle)
                    .padding([.horizontal, .top], 20).padding(.bottom, 12)
                ScrollView {
                    BotChannelsSettings(store: store, botId: bot.id)
                        .environment(\.botQuietFooters, true)
                        .padding(.horizontal, 8)
                }
                .frame(height: 460)
                HStack {
                    Spacer()
                    SButton("Skip") { onCreated(bot) }
                        .keyboardShortcut(.cancelAction)
                    SButton("Open \(bot.name)", prominent: true) { onCreated(bot) }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(20)
            }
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
        let wantedApps = apps
        Task {
            let result = await store.createBot(name: finalName, avatar: emoji, template: template,
                                               engine: engine, persona: custom, mode: pickedMode)
            switch result {
            case .success(let bot):
                // The daemon applied the template's apps and proactive settings; what changed
                // here is saved over them before the next step.
                if let patch = BotCreationText.appsPatch(for: bot, wanted: wantedApps),
                   let e = await store.updateBotError(bot.id, patch: patch) {
                    _ = ToastCenter.shared.show(.warning, "Apps not saved", description: e.displayMessage)
                }
                if proactiveOn != (BotProactiveSettings.template(template) != nil) {
                    _ = await store.saveBotProactiveSettings(bot.id, proactiveSettings)
                }
                creating = false
                created = bot
                go(.channels)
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

    // MARK: Pieces

    private func header(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(subtitle).font(SFont.ui(12.5)).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            content()
        }
    }
}
