import FondationKit
import SwiftUI

/// [bots] Engine of a bot on iPhone and iPad, in its Settings tab and in the New bot sheet, with
/// the same rules as the Mac (`BotEngineSection`): "Provider" (an agent of the daemon, as for a
/// thread) or "Native API" (the daemon calls Anthropic, xAI or OpenAI itself with a key kept in
/// its vault). Every pick goes to `engine` at once; the host decides when it is saved.
///
/// The key typed here goes to the Mac's vault with `putNativeKey`, through the same connection as
/// every bot change (Fondation Connect or the local network). It is never written to this
/// device: no Keychain, no UserDefaults, no log. The field is cleared after a save, after a
/// failed save, when the vendor changes, on a switch to Provider and when the view goes away.
struct MobileBotEngineSection: View {
    @Bindable var store: FondationStoreViewModel
    @Binding var engine: BotEngineDTO
    /// The bot being edited; nil in the New bot sheet.
    var botId: String?
    /// Refusal of the last create or save; a native one is shown under its field.
    var refusal: BotsAPIError?
    /// Existing native bot: its daily cost limit (`limits.maxCostUsdPerDay`, in dollars).
    var costLimitUsd: Double?
    /// Saves a new daily cost limit in whole dollars; true when stored.
    var saveCostLimit: ((Int) async -> Bool)?

    @State private var vendors: [NativeVendorInfo] = []
    @State private var vendorsLoaded = false
    @State private var vendorsError: BotsAPIError?
    @State private var showsNative = false
    @State private var localDraft: NativeEngineDraft?
    @State private var key = ""
    @State private var savingKey = false
    @State private var keyError: BotsAPIError?
    @State private var confirmRemove = false
    @State private var cost: BotDayCost?
    @State private var costFailed = false
    @Environment(\.mobileBotQuietFooters) private var quiet

    static let vendorsUnavailable = "This daemon cannot run native bots yet. Update Fondation on your Mac."

    var body: some View {
        VStack(spacing: 18) {
            engineSection
            if showsNative, draft != nil {
                keySection
                if botId != nil, engine.isNative { spendingSection }
            }
        }
        .task {
            await loadVendors()
            #if DEBUG
            // Captures (Debug builds only): -FONDATION_BOTS_ENGINE native opens the New bot sheet
            // on Native API, as on the Mac.
            let hook = UserDefaults.standard.string(forKey: "FONDATION_BOTS_ENGINE") ?? ProcessInfo.processInfo.environment["FONDATION_BOTS_ENGINE"]
            if botId == nil, hook == "native" { switchKind("native") }
            #endif
        }
        .task(id: costTaskId) { await loadCost() }
        .onAppear { showsNative = engine.isNative }
        .onDisappear { key = "" }
        .onChange(of: engine) { _, new in
            showsNative = new.isNative
            if let d = NativeEngineDraft(engine: new) { localDraft = d }
        }
        .onChange(of: draft?.vendor) { _, _ in
            key = ""
            keyError = nil
        }
        .confirmationDialog("Remove the \(vendorLabel) key?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove key", role: .destructive) { removeKey() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Bots that use this vendor's key stop at their next turn until you add a key again.")
        }
    }

    private var host: String { msHostLabel(store) }

    // MARK: Engine

    private var engineSection: some View {
        MSSection("Engine", footer: quiet ? nil : showsNative ? "The daemon on \(host) calls the vendor's API with your key and counts what it costs." : "The agent that runs the bot's turns on \(host), as for a chat.") {
            VStack(alignment: .leading, spacing: 6) {
                // Same solid control as the bot page tabs.
                BotSegmentedTabs([BotSegment(id: "provider", title: "Provider"), BotSegment(id: "native", title: "Native API")],
                                 selection: showsNative ? "native" : "provider") { switchKind($0) }
                    .accessibilityLabel("Engine")
                fieldRefusal(.engine)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            MSSeparator()
            if showsNative {
                if vendorsLoaded && vendors.isEmpty && draft == nil {
                    MSRowLayout(label: "Native API not available", description: vendorsError?.displayMessage ?? Self.vendorsUnavailable)
                } else {
                    menuRow("Vendor", value: vendorLabel, options: vendorOptions) { setVendor($0) }
                    fieldRefusal(.vendor).padding(.horizontal, 16)
                    MSSeparator()
                    menuRow("Model", value: draft?.model ?? "Choose", options: (draft?.modelOptions(in: vendors) ?? []).map { ($0, $0) }) { setNativeModel($0) }
                    fieldRefusal(.model).padding(.horizontal, 16).padding(.bottom, refusalField == .model ? 10 : 0)
                }
            } else if store.providers.isEmpty {
                MSRowLayout(label: "No providers available", description: "Connect to your Mac to choose a provider.")
            } else {
                menuRow("Provider", value: providerLabel, options: store.providers.map { ($0.instanceId, $0.label) }) { setProvider($0) }
                MSSeparator()
                menuRow("Model", value: providerModelLabel, options: providerModelOptions) { setProviderModel($0) }
            }
        }
    }

    private func switchKind(_ kind: String) {
        if kind == "native" {
            showsNative = true
            guard !engine.isNative else { return }
            if let d = localDraft ?? NativeEngineDraft.initial(in: vendors) {
                localDraft = d
                engine = d.engine
            }
        } else {
            showsNative = false
            // No key stays typed in a panel that is no longer shown.
            key = ""
            keyError = nil
            guard engine.isNative || engine.kind != "provider" else { return }
            let preferred = store.settings?.defaultProviderInstanceId
            let available = store.providers.filter(\.available)
            if let p = available.first(where: { $0.instanceId == preferred }) ?? available.first ?? store.providers.first {
                engine = .provider(p.instanceId, model: p.defaultModel ?? p.models.first?.id ?? "")
            }
        }
    }

    // MARK: Provider

    private var providerLabel: String {
        let id = engine.providerInstanceId ?? ""
        return store.providers.first { $0.instanceId == id }?.label ?? (id.isEmpty ? "Choose" : id)
    }

    private var providerModelLabel: String {
        let provider = store.providers.first { $0.instanceId == engine.providerInstanceId }
        let model = engine.model ?? ""
        return provider?.models.first { $0.id == model }?.label ?? (model.isEmpty ? "Default" : model)
    }

    private var providerModelOptions: [(String, String)] {
        let provider = store.providers.first { $0.instanceId == engine.providerInstanceId }
        return (provider?.models ?? []).map { ($0.id, $0.label) }
    }

    private func setProvider(_ id: String) {
        guard !id.isEmpty, id != engine.providerInstanceId,
              let p = store.providers.first(where: { $0.instanceId == id }) else { return }
        engine = .provider(id, model: p.defaultModel ?? p.models.first?.id ?? "")
    }

    private func setProviderModel(_ model: String) {
        guard !model.isEmpty, model != engine.model, let p = engine.providerInstanceId else { return }
        engine = .provider(p, model: model)
    }

    // MARK: Native

    private var draft: NativeEngineDraft? { NativeEngineDraft(engine: engine) ?? localDraft }

    private var vendorInfo: NativeVendorInfo? { vendors.first { $0.vendor == draft?.vendor } }

    private var vendorLabel: String { vendorInfo?.label ?? draft?.vendor ?? "vendor" }

    private var vendorOptions: [(String, String)] {
        var opts = vendors.map { ($0.vendor, $0.label) }
        if let v = draft?.vendor, !v.isEmpty, !opts.contains(where: { $0.0 == v }) { opts.append((v, v)) }
        return opts
    }

    private func setVendor(_ vendor: String) {
        guard var d = draft else { return }
        d.select(vendor: vendor, in: vendors)
        guard d != draft else { return }
        localDraft = d
        engine = d.engine
    }

    private func setNativeModel(_ model: String) {
        guard var d = draft, !model.isEmpty, model != d.model else { return }
        d.model = model
        localDraft = d
        engine = d.engine
    }

    // MARK: Key

    /// The engine uses the vendor's own key name; a custom `BOT_*` name set elsewhere is shown.
    private var usesVendorKey: Bool { draft?.secretId == vendorInfo?.secretId }

    private var hasKey: Bool { vendorInfo?.hasKey == true && usesVendorKey }

    private var keySection: some View {
        MSSection("API key", footer: "Sent once to the vault on \(host), never kept on this device.") {
            VStack(alignment: .leading, spacing: 10) {
                keyState
                SecureField(hasKey ? "Replace the saved key" : NativeEngineDraft.keyHint(hasKey: false, host: host, label: vendorLabel), text: $key)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textContentType(.none)
                    .privacySensitive()
                    .submitLabel(.done)
                    .onSubmit(saveKey)
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .msInnerField()
                    .accessibilityLabel("\(vendorLabel) API key")
                if !keyTransportAllowed {
                    message(NativeKeyTransport.refusedMessage)
                } else if let problem = NativeEngineDraft.keyInputProblem(key) {
                    message(problem)
                } else if let keyError {
                    message(keyError.displayMessage)
                } else {
                    fieldRefusal(.key)
                }
                HStack(spacing: 10) {
                    Button(savingKey ? "Saving…" : "Save on \(host)") { saveKey() }
                        .buttonStyle(.bordered)
                        .disabled(!canSaveKey)
                    if hasKey {
                        Button("Remove key", role: .destructive) { confirmRemove = true }
                            .textFont(MSType.footnote)
                    }
                }
            }
            .padding(MSMetrics.innerPad)
        }
    }

    @ViewBuilder
    private var keyState: some View {
        if let d = draft, !usesVendorKey, !d.secretId.isEmpty {
            Text("Uses the key stored as \(d.secretId)").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
        } else if vendorInfo != nil {
            HStack(spacing: 6) {
                Circle().fill(hasKey ? MStyle.emerald : MStyle.danger).frame(width: 7, height: 7)
                Text(hasKey ? NativeEngineDraft.keyHint(hasKey: true, host: host, label: vendorLabel) : "No key")
                    .textFont(MSType.footnoteMedium)
                    .foregroundStyle(hasKey ? MStyle.muted : MStyle.danger)
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// I5: a key goes to the Mac only through Fondation Connect (the tunnel's local end), never
    /// over plain HTTP on the local network (`NativeKeyTransport`).
    private var keyTransportAllowed: Bool { NativeKeyTransport.allows(store.baseURL) }

    private var canSaveKey: Bool {
        !savingKey && store.isConnected && keyTransportAllowed && draft != nil && vendorInfo != nil
            && !NativeEngineDraft.trimmedKey(key).isEmpty
            && NativeEngineDraft.keyInputProblem(key) == nil
    }

    private func saveKey() {
        guard canSaveKey, let vendor = draft?.vendor else { return }
        let typed = NativeEngineDraft.trimmedKey(key)
        savingKey = true
        keyError = nil
        Task {
            defer { savingKey = false }
            do throws(BotsAPIError) {
                try await store.putNativeKey(vendor: vendor, key: typed)
                key = ""
                MobileBotNotices.shared.success("\(vendorLabel) key saved on \(host)")
                await loadVendors()
            } catch {
                // Not saved. A refusal of the daemon clears the key (the user pastes it again);
                // a network failure keeps it for another try (m-5).
                if !NativeEngineDraft.keepsKeyAfterSaveFailure(error) { key = "" }
                keyError = error
            }
        }
    }

    private func removeKey() {
        guard let vendor = draft?.vendor else { return }
        keyError = nil
        Task {
            do throws(BotsAPIError) {
                try await store.deleteNativeKey(vendor: vendor)
                MobileBotNotices.shared.success("\(vendorLabel) key removed")
                await loadVendors()
            } catch {
                keyError = error
            }
        }
    }

    // MARK: Spending

    private var costTaskId: String { "\(botId ?? "")|\(engine.isNative)|\(costLimitUsd ?? -1)" }

    private var spendingSection: some View {
        MSSection("Spending", footer: "Whole dollars, at least $1. Turns stop once today's spend reaches the limit.") {
            // Own row: the detail of MSRowLayout cut "1.23 $ of 5.00 $ today" in the middle.
            HStack(spacing: 12) {
                Text("Today").textFont(MSType.body).foregroundStyle(MStyle.fg)
                Spacer(minLength: 8)
                Text(cost?.line ?? (costFailed ? "Could not be read" : "…"))
                    .textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    .multilineTextAlignment(.trailing).layoutPriority(1)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
            if let costLimitUsd, let saveCostLimit {
                MSSeparator()
                HStack(spacing: 12) {
                    Text("Daily cost limit ($)").textFont(MSType.body).foregroundStyle(MStyle.fg)
                    Spacer(minLength: 8)
                    Text("$").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                    MobileBotNumberField(shown: BotSettingsPatch.dollarsText(costLimitUsd), range: 1...1000,
                                         label: "Daily cost limit in whole dollars",
                                         hint: "Enter whole dollars, at least $1.", save: saveCostLimit)
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
                .frame(minHeight: 44)
                if let warning = NativeEngineDraft.costLimitWarning(costLimitUsd) {
                    message(warning).padding(.horizontal, 16).padding(.bottom, 11)
                }
            }
        }
    }

    // MARK: Loading

    private func loadVendors() async {
        do throws(BotsAPIError) {
            vendors = try await store.nativeVendors()
            vendorsError = nil
        } catch {
            vendorsError = error
        }
        vendorsLoaded = true
    }

    private func loadCost() async {
        guard let botId, engine.isNative else { cost = nil; return }
        do throws(BotsAPIError) {
            cost = try await store.botCost(botId: botId)
            costFailed = false
        } catch {
            cost = nil
            costFailed = true
        }
    }

    // MARK: Layout

    private var refusalField: NativeEngineField? { refusal?.engineField(nativeEngine: engine.isNative) }

    /// A refusal decided on its code, when it belongs under `field`.
    @ViewBuilder
    private func fieldRefusal(_ field: NativeEngineField) -> some View {
        if let refusal, refusalField == field {
            message(refusal.displayMessage)
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).textFont(MSType.footnote).foregroundStyle(FondationPalette.diffRed)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(text)
    }

    private func menuRow(_ label: String, value: String, options: [(String, String)], pick: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(options, id: \.0) { o in
                Button { pick(o.0) } label: {
                    if o.0 == value || o.1 == value { Label(o.1, systemImage: "checkmark") } else { Text(o.1) }
                }
            }
        } label: {
            MSRowLayout(label: label, detail: value) {
                Image(systemName: "chevron.up.chevron.down").glyphFont(12, weight: .semibold).foregroundStyle(MStyle.chevron)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityLabel("\(label), \(value)")
    }
}
