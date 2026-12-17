import FondationKit
import SwiftUI

/// [bots] "New bot" sheet on iPhone and iPad (docs/bots/SPEC.md 8.1 and 8.2): the same four
/// templates as the Mac, which prefill persona, mode and allowed apps on the daemon, plus name,
/// avatar (an emoji) and engine (a provider and its model, or a native API with its vendor, model
/// and key, `MobileBotEngineSection`). Creates the bot with `POST /api/bots`.
struct MobileNewBotSheet: View {
    @Bindable var store: FondationStoreViewModel
    let onCreated: (Bot) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var template: BotTemplate = .assistant
    @State private var name = ""
    @State private var avatar = ""
    @State private var engine = BotEngineDTO(kind: "")
    /// Refusal of the last Create; a native one is shown under its engine field.
    @State private var refusal: BotsAPIError?
    @State private var creating = false
    @State private var failure: String?
    @FocusState private var nameFocused: Bool
    /// Proactive on create: on for the templates that come proactive (SPEC 13.1).
    @State private var proactiveOn = BotProactiveSettings.template(.assistant) != nil

    var body: some View {
        NavigationStack {
            MSPage(spacing: 18) {
                MSSection("Template", footer: "A template fills in the persona, the mode and the allowed apps. You can change them later in the bot's settings.") {
                    ForEach(Array(BotTemplate.allCases.enumerated()), id: \.offset) { i, t in
                        MSChoice(label: BotProactiveSettings.template(t) != nil ? "\(t.title) ✦" : t.title,
                                 description: Self.summary(t), selected: template == t, separated: i > 0) {
                            template = t
                            proactiveOn = BotProactiveSettings.template(t) != nil
                        }
                    }
                }
                MSSection("Bot") {
                    HStack(spacing: 12) {
                        Text("Name").font(MSType.body).foregroundStyle(T3M.fg)
                        Spacer(minLength: 8)
                        TextField(Self.suggestedName(template), text: $name)
                            .focused($nameFocused)
                            .submitLabel(.done)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("Name")
                    }
                    .padding(.horizontal, 16).frame(minHeight: 48)
                    MSSeparator()
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Avatar").font(MSType.body).foregroundStyle(T3M.fg)
                            Text("An emoji, shown next to its name").font(MSType.footnote).foregroundStyle(T3M.muted)
                        }
                        Spacer(minLength: 8)
                        TextField("Emoji", text: $avatar)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                            .accessibilityLabel("Avatar emoji")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 58)
                }
                MSSection(footer: proactiveOn ? BotProactiveText.summary(proactiveSettings) : "The bot only answers what it receives. You can turn this on later in its settings.") {
                    MSSwitch(icon: "sparkle", label: "Proactive", subtitle: proactiveOn ? "Checks in and writes first" : nil,
                             isOn: $proactiveOn.animation(MobileMotion.spring))
                }
                MobileBotEngineSection(store: store, engine: $engine, refusal: refusal)
                if let failure {
                    Text(failure).font(MSType.footnote).foregroundStyle(FondationPalette.diffRed)
                        .padding(.horizontal, 16)
                        .accessibilityLabel("Could not create the bot: \(failure)")
                }
            }
            .navigationTitle("New bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        ProgressView()
                    } else {
                        Button("Create") { create() }
                            .fontWeight(.semibold)
                            .disabled(!Self.engineIsComplete(engine))
                    }
                }
            }
        }
        .presentationDetents([.large])
        .task {
            if store.providers.isEmpty { await store.refreshProviders() }
            if engine.kind.isEmpty { pickDefaultProvider() }
        }
        .onChange(of: store.providers) { _, _ in if engine.kind.isEmpty { pickDefaultProvider() } }
        // A new pick answers the refusal it was shown for.
        .onChange(of: engine) { _, _ in refusal = nil }
    }

    private var proactiveSettings: BotProactiveSettings {
        var s = BotProactiveSettings.template(template) ?? BotProactiveSettings()
        s.enabled = proactiveOn
        return s
    }

    /// What the template prefills (crates/fondation-bots/src/templates.rs).
    static func summary(_ t: BotTemplate) -> String {
        switch t {
        case .assistant: "Auto · Safari, Mail, Calendar, Finder, Notes"
        case .opsNight: "Auto · Terminal, Xcode, Simulator"
        case .appOperator: "Supervised · no apps allowed yet"
        case .empty: "Supervised · nothing filled in"
        case .unknown: ""
        }
    }

    /// Name used when the field is left empty.
    static func suggestedName(_ t: BotTemplate) -> String {
        switch t {
        case .assistant: "Assistant"
        case .opsNight: "Night Ops"
        case .appOperator: "App Operator"
        case .empty, .unknown: "My bot"
        }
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

    private func create() {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = typed.isEmpty ? Self.suggestedName(template) : typed
        failure = nil
        refusal = nil
        creating = true
        Task {
            let result = await store.createBot(name: finalName, avatar: avatar.trimmingCharacters(in: .whitespacesAndNewlines),
                                               template: template, engine: engine)
            switch result {
            case .success(let bot):
                // The daemon applied the template's proactive settings; a changed switch is saved over them.
                if proactiveOn != (BotProactiveSettings.template(template) != nil) {
                    _ = await store.saveBotProactiveSettings(bot.id, proactiveSettings)
                }
                creating = false
                MobileToastCenter.shared.success("\(bot.name) is ready")
                onCreated(bot)
            case .failure(let e) where e.engineField(nativeEngine: engine.isNative) != nil:
                creating = false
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
