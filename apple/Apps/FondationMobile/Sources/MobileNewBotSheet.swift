import FondationKit
import SwiftUI

/// [bots] "New bot" sheet on iPhone and iPad ([BOT-8], docs/bots/SPEC.md 8.1 and 8.2), the same
/// steps as the Mac in a `NavigationStack`: 1 Choose a starting point, 2 Make it yours (name,
/// emoji, engine, permissions, apps, checks in, persona), then 3 Reach it from (Telegram, iMessage;
/// optional). A template prefills persona, mode, allowed apps and proactive settings on the
/// daemon; what changed here is saved right after `POST /api/bots`. The helper's permissions are
/// granted on the Mac, so there is no permissions step here.
struct MobileNewBotSheet: View {
    @Bindable var store: FondationStoreViewModel
    let onCreated: (Bot) -> Void
    @Environment(\.dismiss) private var dismiss

    enum Step: Hashable { case personalize, channels }

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var path: [Step] = []
    @State private var created: Bot?
    @State private var template: BotTemplate = .assistant
    @State private var name = ""
    @State private var avatar = ""
    @State private var engine = BotEngineDTO(kind: "")
    /// Refusal of the last Create; a native one is shown under its engine field.
    @State private var refusal: BotsAPIError?
    @State private var creating = false
    @State private var failure: String?
    @State private var persona = BotTemplate.assistant.presetPersona
    @State private var mode: BotMode = BotTemplate.assistant.presetMode
    @State private var apps: [String] = BotTemplate.assistant.presetApps
    @State private var newApp = ""
    @State private var showsEngine = false
    @State private var showsPersona = false
    @State private var confirmFullAccess = false
    @FocusState private var nameFocused: Bool
    /// Proactive on create: on for the templates that come proactive (SPEC 13.1).
    @State private var proactiveOn = BotProactiveSettings.template(.assistant) != nil

    private var finalName: String {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? BotCreationText.suggestedName(template) : typed
    }

    var body: some View {
        NavigationStack(path: $path) {
            startStep
                .navigationDestination(for: Step.self) { step in
                    switch step {
                    case .personalize: personalizeStep
                    case .channels: channelsStep
                    }
                }
        }
        .presentationDetents([.large])
        // Grouped page and solid cards, as the bot's other pages (Wave 2).
        .environment(\.msCardFill, MobileBotSurface.card)
        .environment(\.msPageFill, MobileBotSurface.page)
        .presentationBackground(MobileBotSurface.page)
        // Once the bot exists, Skip or Done closes the sheet and opens its page.
        .interactiveDismissDisabled(created != nil)
        .task {
            if store.providers.isEmpty { await store.refreshProviders() }
            if engine.kind.isEmpty { pickDefaultProvider() }
        }
        .onChange(of: store.providers) { _, _ in if engine.kind.isEmpty { pickDefaultProvider() } }
        // A new pick answers the refusal it was shown for.
        .onChange(of: engine) { _, _ in refusal = nil }
        .onChange(of: template) { old, new in
            // What the user has not touched follows the template.
            if persona == old.presetPersona { persona = new.presetPersona }
            if mode == old.presetMode { mode = new.presetMode }
            if apps == old.presetApps { apps = new.presetApps }
            proactiveOn = BotProactiveSettings.template(new) != nil
        }
    }

    // MARK: 1 Choose a starting point

    private var startStep: some View {
        MSPage(spacing: 12) {
            BotCreationStepDots(count: 3, current: 0).frame(maxWidth: .infinity)
            // The same drawn mark as the empty Bots page, smaller: one calm header for the flow.
            VStack(spacing: 10) {
                BotsHeroMark(size: 92).tint(MStyle.primary)
                Text("A bot works on your Mac with its own chat, memory and journal.")
                    .textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            ForEach(BotTemplate.allCases, id: \.self) { t in
                Button {
                    template = t
                    Haptics.select()
                } label: { templateCard(t) }
                .buttonStyle(.plain)
                .accessibilityLabel("\(t.title): \(BotCreationText.sentence(t))")
                .accessibilityAddTraits(t == template ? [.isButton, .isSelected] : .isButton)
            }
        }
        .sheetTitle(BotCreationText.startTitle)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Next") { path.append(.personalize) }
                    .fontWeight(.semibold)
            }
        }
    }

    private func templateCard(_ t: BotTemplate) -> some View {
        let selected = t == template
        let large = typeSize.isAccessibilitySize
        // Accessibility text sizes: the words take the width of the card, under the face.
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return layout {
            BotTemplateFace(t, size: 46)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(t.title).textFont(MSType.headline).fontWeight(.semibold).foregroundStyle(MStyle.fg)
                    if BotProactiveSettings.template(t) != nil {
                        Text("✦").textFont(MSType.footnote).foregroundStyle(MStyle.primary)
                            .accessibilityLabel("Proactive")
                    }
                }
                Text(BotCreationText.sentence(t)).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if !t.presetApps.isEmpty {
                    Text(t.presetApps.map(BotAppName.displayName).joined(separator: " · "))
                        .textFont(MSType.caption).foregroundStyle(MStyle.muted)
                        .textLines(1)
                }
            }
            if !large {
                Spacer(minLength: 0)
                templateMark(selected)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) { if large { templateMark(selected).padding(14) } }
        .background(MobileBotSurface.card, in: RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous)
            .strokeBorder(selected ? MStyle.primary : MStyle.borderSubtle, lineWidth: selected ? 2 : 0.5))
        .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        .animation(MobileMotion.snappy, value: selected)
    }

    private func templateMark(_ selected: Bool) -> some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .glyphFont(20)
            .foregroundStyle(selected ? MStyle.primary : MStyle.chevron)
            .accessibilityHidden(true)
    }

    // MARK: 2 Make it yours

    private var personalizeStep: some View {
        MSPage(spacing: 18) {
            BotCreationStepDots(count: 3, current: 1).frame(maxWidth: .infinity)
            MSSection("Bot") {
                HStack(spacing: 12) {
                    Text("Name").textFont(MSType.body).foregroundStyle(MStyle.fg)
                    Spacer(minLength: 8)
                    TextField(BotCreationText.suggestedName(template), text: $name)
                        .focused($nameFocused)
                        .submitLabel(.done)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("Name")
                }
                .padding(.horizontal, 16).frame(minHeight: 48)
                MSSeparator()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Emoji").textFont(MSType.body).foregroundStyle(MStyle.fg)
                        Text("Shown on its face").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    }
                    Spacer(minLength: 8)
                    TextField("🙂", text: $avatar)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                        .accessibilityLabel("Avatar emoji")
                }
                .padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 58)
            }
            engineSection
            MSSection("Permissions", footer: Self.modeDetail(mode)) {
                ForEach(Array(BotMode.allCases.enumerated()), id: \.offset) { i, m in
                    MSChoice(label: MobileBotSettingsTab.modeSentence(m), description: m.title, selected: mode == m, separated: i > 0) {
                        mode = m
                    }
                }
            }
            appsSection
            MSSection(footer: proactiveOn ? BotProactiveText.summary(proactiveSettings) : "The bot only answers what it receives. You can turn this on later in its settings.") {
                MSSwitch(icon: "sparkle", label: "Checks in", subtitle: proactiveOn ? "Checks in and writes first" : nil,
                         isOn: $proactiveOn.animation(MobileMotion.spring))
            }
            personaSection
            if let failure {
                Text(failure).textFont(MSType.footnote).foregroundStyle(FondationPalette.diffRed)
                    .padding(.horizontal, 16)
                    .accessibilityLabel("Could not create the bot: \(failure)")
            }
        }
        .sheetTitle(BotCreationText.personalizeTitle)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if creating {
                    ProgressView()
                } else {
                    // One word: with the name of the bot, the bar has no room left for the title of the step.
                    Button("Create") { create() }
                        .fontWeight(.semibold)
                        .accessibilityLabel(BotCreationText.createTitle(name: finalName))
                        .disabled(!Self.engineIsComplete(engine))
                }
            }
        }
        .alert("Give \(finalName) full access?", isPresented: $confirmFullAccess) {
            Button("Cancel", role: .cancel) {}
            Button("Give full access", role: .destructive) { create(confirmed: true) }
        } message: {
            Text("It acts without asking, even outside its allowed apps and folders. Turns started by a webhook still ask.")
        }
    }

    /// One line "Claude · Opus 5.5" with Change; the full picker on demand, or when a pick is
    /// missing or was refused.
    @ViewBuilder
    private var engineSection: some View {
        let summary = BotCreationText.engineSummary(engine, providers: store.providers)
        if showsEngine || summary == nil || refusal != nil {
            MobileBotEngineSection(store: store, engine: $engine, refusal: refusal)
            if summary != nil, refusal == nil {
                MSTextButton(label: "Done") { withAnimation(MobileMotion.snappy) { showsEngine = false } }
            }
        } else if let summary {
            MSSection("Engine") {
                MSActionRow(label: summary, value: "Change") {
                    withAnimation(MobileMotion.snappy) { showsEngine = true }
                }
            }
        }
    }

    private var appsSection: some View {
        MSSection("Can use", footer: "Apps on your Mac the bot may act in. Add one by its bundle ID, like com.apple.Notes.") {
            if apps.isEmpty {
                Text("No apps yet").textFont(MSType.body).foregroundStyle(MStyle.muted)
                    .padding(.horizontal, 16).frame(minHeight: 48)
            }
            ForEach(Array(apps.enumerated()), id: \.element) { i, id in
                VStack(spacing: 0) {
                    if i > 0 { MSSeparator() }
                    HStack {
                        Text(BotAppName.displayName(id)).textFont(MSType.body).foregroundStyle(MStyle.fg)
                        Spacer()
                        Button { withAnimation(MobileMotion.snappy) { apps.removeAll { $0 == id } } } label: {
                            Image(systemName: "minus.circle.fill").glyphFont(18).foregroundStyle(FondationPalette.diffRed)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(BotAppName.displayName(id))")
                    }
                    .padding(.horizontal, 16).frame(minHeight: 48)
                }
            }
            MSSeparator()
            HStack(spacing: 8) {
                TextField("Bundle ID", text: $newApp)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(addApp)
                    .accessibilityLabel("App bundle ID")
                Button(action: addApp) { Image(systemName: "plus.circle.fill").glyphFont(20) }
                    .buttonStyle(.plain).foregroundStyle(MStyle.primary)
                    .disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Add app")
            }
            .padding(.horizontal, 16).frame(minHeight: 48)
        }
    }

    private var personaSection: some View {
        MSSection {
            Button {
                withAnimation(MobileMotion.snappy) { showsPersona.toggle() }
            } label: {
                HStack {
                    Text("Customize persona").textFont(MSType.body).foregroundStyle(MStyle.fg)
                    if persona != template.presetPersona {
                        Text("Edited").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").glyphFont(13, weight: .semibold).foregroundStyle(MStyle.chevron)
                        .rotationEffect(.degrees(showsPersona ? 90 : 0))
                }
                .padding(.horizontal, 16).frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .accessibilityValue(showsPersona ? "Expanded" : "Collapsed")
            if showsPersona {
                MSSeparator()
                TextEditor(text: $persona)
                    .textFont(MSType.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 120)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .accessibilityLabel("Persona")
            }
        }
    }

    // MARK: 3 Reach it from

    @ViewBuilder
    private var channelsStep: some View {
        if let bot = created {
            MobileBotChannels(store: store, botId: bot.id)
                .safeAreaInset(edge: .top) {
                    VStack(spacing: 8) {
                        BotCreationStepDots(count: 3, current: 2)
                        Text("\(bot.name) is ready. " + BotCreationText.channelsSubtitle)
                            .textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(MobileBotSurface.page)
                }
                .sheetTitle(BotCreationText.channelsTitle)
                .navigationBarBackButtonHidden(true)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Skip") { finish(bot) }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { finish(bot) }.fontWeight(.semibold)
                    }
                }
        }
    }

    private func finish(_ bot: Bot) {
        onCreated(bot)
    }

    // MARK: Create

    private var proactiveSettings: BotProactiveSettings {
        var s = BotProactiveSettings.template(template) ?? BotProactiveSettings()
        s.enabled = proactiveOn
        return s
    }

    static func modeDetail(_ m: BotMode) -> String {
        switch m {
        case .supervised: "Every action that changes something waits for your OK."
        case .auto: "Acts alone inside its allowed apps and folders, asks for anything else."
        case .fullAccess: "Acts without asking, even outside its lists. Turns started by a webhook still ask."
        case .unknown: ""
        }
    }

    private func addApp() {
        let id = newApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        newApp = ""
        if !apps.contains(id) { withAnimation(MobileMotion.snappy) { apps.append(id) } }
    }

    private func pickDefaultProvider() {
        let available = store.providers.filter(\.available)
        let preferred = store.settings?.defaultProviderInstanceId
        guard let p = available.first(where: { $0.instanceId == preferred }) ?? available.first ?? store.providers.first else { return }
        engine = .provider(p.instanceId, model: p.defaultModel ?? p.models.first?.id ?? "")
    }

    /// A provider with a model, or a native engine with vendor, model and key name. A missing
    /// key does not block Create (the bot reports it at its first turn).
    static func engineIsComplete(_ e: BotEngineDTO) -> Bool {
        if e.isNative {
            return !(e.vendor ?? "").isEmpty && !(e.model ?? "").isEmpty && !(e.secretId ?? "").isEmpty
        }
        return e.kind == "provider" && !(e.providerInstanceId ?? "").isEmpty && !(e.model ?? "").isEmpty
    }

    /// A Full access bot is created only after a confirmation, as in its settings.
    private func create(confirmed: Bool = false) {
        guard !creating else { return }
        if mode == .fullAccess && !confirmed {
            confirmFullAccess = true
            return
        }
        failure = nil
        refusal = nil
        creating = true
        let custom = persona == template.presetPersona ? nil : persona
        let pickedMode = mode == template.presetMode ? nil : mode
        let wantedApps = apps
        Task {
            let result = await store.createBot(name: finalName, avatar: avatar.trimmingCharacters(in: .whitespacesAndNewlines),
                                               template: template, engine: engine, persona: custom, mode: pickedMode)
            switch result {
            case .success(let bot):
                // The daemon applied the template's apps and proactive settings; what changed
                // here is saved over them.
                if let patch = BotCreationText.appsPatch(for: bot, wanted: wantedApps),
                   let e = await store.updateBotError(bot.id, patch: patch) {
                    MobileToastCenter.shared.failure("Apps not saved", message: e.displayMessage)
                }
                if proactiveOn != (BotProactiveSettings.template(template) != nil) {
                    _ = await store.saveBotProactiveSettings(bot.id, proactiveSettings)
                }
                creating = false
                created = bot
                Haptics.success()
                path.append(.channels)
            case .failure(let e) where e.engineField(nativeEngine: engine.isNative) != nil:
                creating = false
                showsEngine = true
                // Shown under its field (model, key...), not at the bottom.
                refusal = e
            case .failure(let e):
                creating = false
                // Any other refusal, the API token one included, at the bottom (I6).
                failure = e.status == 0 ? "The daemon did not answer. Try again." : e.displayMessage
            }
        }
    }
}
