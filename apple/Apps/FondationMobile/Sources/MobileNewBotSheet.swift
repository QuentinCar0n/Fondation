import FondationKit
import SwiftUI

/// [bots] "New bot" sheet on iPhone and iPad (docs/bots/SPEC.md 8.1 and 8.2): the same four
/// templates as the Mac, which prefill persona, mode and allowed apps on the daemon, plus name,
/// avatar (an emoji), provider and model. Creates the bot with `POST /api/bots`.
struct MobileNewBotSheet: View {
    @Bindable var store: FondationStoreViewModel
    let onCreated: (Bot) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var template: BotTemplate = .assistant
    @State private var name = ""
    @State private var avatar = ""
    @State private var providerId = ""
    @State private var model = ""
    @State private var creating = false
    @State private var failure: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack {
            MSPage(spacing: 18) {
                MSSection("Template", footer: "A template fills in the persona, the mode and the allowed apps. You can change them later in the bot's settings.") {
                    ForEach(Array(BotTemplate.allCases.enumerated()), id: \.offset) { i, t in
                        MSChoice(label: t.title, description: Self.summary(t), selected: template == t, separated: i > 0) {
                            template = t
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
                MSSection("Engine", footer: "The agent that runs the bot's turns on your Mac, as for a thread.") {
                    if store.providers.isEmpty {
                        MSRowLayout(label: "No providers available", description: "Connect to your Mac to choose a provider.")
                    } else {
                        pickerRow("Provider", value: store.providers.first { $0.instanceId == providerId }?.label ?? "Choose",
                                  options: store.providers.map { ($0.instanceId, $0.label) }) { id in
                            providerId = id
                            model = defaultModel(for: id)
                        }
                        MSSeparator()
                        let models = store.providers.first { $0.instanceId == providerId }?.models ?? []
                        pickerRow("Model", value: models.first { $0.id == model }?.label ?? (model.isEmpty ? "Default" : model),
                                  options: models.map { ($0.id, $0.label) }) { model = $0 }
                    }
                }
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
                            .disabled(providerId.isEmpty)
                    }
                }
            }
        }
        .presentationDetents([.large])
        .task {
            if store.providers.isEmpty { await store.refreshProviders() }
            if providerId.isEmpty { pickDefaultProvider() }
        }
        .onChange(of: store.providers) { _, _ in if providerId.isEmpty { pickDefaultProvider() } }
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

    private func pickerRow(_ label: String, value: String, options: [(String, String)], pick: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(options, id: \.0) { o in
                Button { pick(o.0) } label: {
                    if o.1 == value { Label(o.1, systemImage: "checkmark") } else { Text(o.1) }
                }
            }
        } label: {
            MSRowLayout(label: label, detail: value) {
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityLabel("\(label), \(value)")
    }

    private func pickDefaultProvider() {
        let available = store.providers.filter(\.available)
        let preferred = store.settings?.defaultProviderInstanceId
        guard let p = available.first(where: { $0.instanceId == preferred }) ?? available.first ?? store.providers.first else { return }
        providerId = p.instanceId
        model = defaultModel(for: p.instanceId)
    }

    private func defaultModel(for id: String) -> String {
        let p = store.providers.first { $0.instanceId == id }
        return p?.defaultModel ?? p?.models.first?.id ?? ""
    }

    private func create() {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = typed.isEmpty ? Self.suggestedName(template) : typed
        failure = nil
        creating = true
        Task {
            let result = await store.createBot(name: finalName, avatar: avatar.trimmingCharacters(in: .whitespacesAndNewlines),
                                               template: template, engine: .provider(providerId, model: model))
            creating = false
            switch result {
            case .success(let bot): onCreated(bot)
            case .failure(let e): failure = e.message
            }
        }
    }
}
