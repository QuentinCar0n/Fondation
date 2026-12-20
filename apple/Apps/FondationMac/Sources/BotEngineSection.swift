import FondationKit
import SwiftUI

/// Engine of a bot, in its Settings tab and in the New bot sheet: "Provider" (an agent of this
/// daemon, as for a thread) or "Native API" (the daemon calls Anthropic, xAI or OpenAI itself,
/// with an API key kept in its vault). Every pick goes to `engine` at once; the host decides
/// when it is saved (Settings: a PATCH per change; sheet: at Create).
///
/// The key is typed in a `SecureField`, sent once with `putNativeKey` and cleared after the
/// save. It is never logged, never kept in state after a save, and never shown back.
struct BotEngineSection: View {
    enum Style { case settings, sheet }

    @Bindable var store: FondationStoreViewModel
    @Binding var engine: BotEngineDTO
    /// The bot being edited; nil in the New bot sheet.
    var botId: String?
    var style: Style = .settings
    /// Refusal of the last create or save; a native one is shown under its field.
    var refusal: BotsAPIError?
    /// Existing native bot: its daily cost limit (`limits.maxCostUsdPerDay`, in dollars).
    var costLimitUsd: Double?
    /// Saves a new daily cost limit in whole dollars; true when stored.
    var saveCostLimit: ((Int) async -> Bool)?

    @Environment(\.colorScheme) private var scheme
    @State private var vendors: [NativeVendorInfo] = []
    @State private var vendorsLoaded = false
    @State private var vendorsError: BotsAPIError?
    /// The segment shown; follows `engine` except while a switch waits for vendors or providers.
    @State private var showsNative = false
    /// Last native pick, for the panel while `engine` is not native yet.
    @State private var localDraft: NativeEngineDraft?
    @State private var key = ""
    @State private var savingKey = false
    @State private var keyError: BotsAPIError?
    @State private var confirmRemove = false
    @State private var cost: BotDayCost?
    @State private var costFailed = false

    static let vendorsUnavailable = "This daemon cannot run native bots yet. Update Fondation."

    var body: some View {
        content
            .task {
                await loadVendors()
                #if DEBUG
                // Captures (Debug builds only): FONDATION_BOTS_ENGINE=native opens the New bot
                // sheet on Native API.
                if style == .sheet, ProcessInfo.processInfo.environment["FONDATION_BOTS_ENGINE"] == "native" { switchKind("native") }
                #endif
            }
            .task(id: costTaskId) { await loadCost() }
            .onAppear { showsNative = engine.isNative }
            .onChange(of: engine) { _, new in
                showsNative = new.isNative
                if let d = NativeEngineDraft(engine: new) { localDraft = d }
            }
            // The typed key never outlives the view (T15, as on iPhone).
            .onDisappear { key = "" }
            .onChange(of: draft?.vendor) { _, _ in
                // Another vendor: its own key state and errors.
                key = ""
                keyError = nil
            }
            .alert("Remove the \(vendorLabel) key?", isPresented: $confirmRemove) {
                Button("Cancel", role: .cancel) {}
                Button("Remove key", role: .destructive) { removeKey() }
            } message: {
                Text("Bots that use this vendor's key stop at their next turn until you add a key again.")
            }
    }

    @ViewBuilder
    private var content: some View {
        switch style {
        case .settings:
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    row
                    if i < rows.count - 1 {
                        Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1).padding(.horizontal, 16)
                    }
                }
            }
        case .sheet:
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in row }
            }
        }
    }

    /// The rows shown, in order (settings rows get a divider between them).
    private var rows: [AnyView] {
        var out: [AnyView] = [AnyView(kindRow)]
        if showsNative {
            if vendorsLoaded && vendors.isEmpty && draft == nil {
                out.append(AnyView(message(vendorsError?.displayMessage ?? Self.vendorsUnavailable, red: true)
                    .padding(.horizontal, style == .settings ? 16 : 0).padding(.vertical, style == .settings ? 12 : 0)))
            } else {
                if style == .sheet {
                    out.append(AnyView(HStack(alignment: .top, spacing: 12) { vendorRow; modelRow }))
                } else {
                    out.append(AnyView(vendorRow))
                    out.append(AnyView(modelRow))
                }
                out.append(AnyView(keyRow))
                if botId != nil, engine.isNative {
                    out.append(AnyView(costRow))
                    if let saveCostLimit, let costLimitUsd { out.append(AnyView(limitRow(costLimitUsd, save: saveCostLimit))) }
                }
            }
        } else if style == .sheet {
            out.append(AnyView(HStack(alignment: .top, spacing: 12) { providerRow; providerModelRow }))
        } else {
            out.append(AnyView(providerRow))
            out.append(AnyView(providerModelRow))
        }
        return out
    }

    // MARK: Kind

    private var kindRow: some View {
        row("Engine", style == .settings ? (showsNative ? "The daemon calls the vendor's API with your key and counts what it costs." : "The agent that runs the bot's turns, as for a thread.") : "") {
            Picker("Engine", selection: Binding(get: { showsNative ? "native" : "provider" }, set: { switchKind($0) })) {
                Text("Provider").tag("provider")
                Text("Native API").tag("native")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityLabel("Engine")
        } below: {
            fieldRefusal(.engine)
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
            let p = store.providers.first { $0.available } ?? store.providers.first
            if let p { engine = .provider(p.instanceId, model: p.defaultModel ?? p.models.first?.id ?? "") }
        }
    }

    // MARK: Provider

    private var providerRow: some View {
        row("Provider") {
            SPicker(value: Binding(get: { engine.providerInstanceId ?? "" }, set: { setProvider($0) }),
                    options: providerOptions, width: 220, label: "Provider")
        }
    }

    private var providerModelRow: some View {
        row("Model") {
            SPicker(value: Binding(get: { engine.model ?? "" }, set: { setProviderModel($0) }),
                    options: providerModelOptions, width: 220, label: "Model")
        }
    }

    private var providerOptions: [(String, String)] {
        var opts = store.providers.map { ($0.instanceId, $0.label) }
        if let current = engine.providerInstanceId, !current.isEmpty, !opts.contains(where: { $0.0 == current }) {
            opts.append((current, current))
        }
        return opts.isEmpty ? [("", "No providers available")] : opts
    }

    private var providerModelOptions: [(String, String)] {
        let provider = store.providers.first { $0.instanceId == engine.providerInstanceId }
        var opts = (provider?.models ?? []).map { ($0.id, $0.label) }
        if let current = engine.model, !current.isEmpty, !opts.contains(where: { $0.0 == current }) {
            opts.append((current, current))
        }
        return opts.isEmpty ? [("", "No models available")] : opts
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

    /// The native engine shown: the stored one, else the last pick.
    private var draft: NativeEngineDraft? { NativeEngineDraft(engine: engine) ?? localDraft }

    private var vendorInfo: NativeVendorInfo? { vendors.first { $0.vendor == draft?.vendor } }

    private var vendorLabel: String { vendorInfo?.label ?? draft?.vendor ?? "vendor" }

    private var vendorRow: some View {
        row("Vendor") {
            SPicker(value: Binding(get: { draft?.vendor ?? "" }, set: { setVendor($0) }), options: vendorOptions, width: 220, label: "Vendor")
        } below: {
            fieldRefusal(.vendor)
        }
    }

    private var modelRow: some View {
        row("Model") {
            SPicker(value: Binding(get: { draft?.model ?? "" }, set: { setNativeModel($0) }), options: nativeModelOptions, width: 220, label: "Model")
        } below: {
            fieldRefusal(.model)
        }
    }

    private var vendorOptions: [(String, String)] {
        var opts = vendors.map { ($0.vendor, $0.label) }
        if let v = draft?.vendor, !v.isEmpty, !opts.contains(where: { $0.0 == v }) { opts.append((v, v)) }
        return opts.isEmpty ? [("", vendorsLoaded ? "No vendors available" : "Loading…")] : opts
    }

    private var nativeModelOptions: [(String, String)] {
        let models = draft?.modelOptions(in: vendors) ?? []
        return models.isEmpty ? [("", "No models available")] : models.map { ($0, $0) }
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

    /// The key the engine uses is the vendor's own (`BOT_<VENDOR>_API_KEY`): its state is known.
    /// A custom `BOT_*` name set elsewhere is shown as it is.
    private var usesVendorKey: Bool { draft?.secretId == vendorInfo?.secretId }

    private var keyRow: some View {
        row("API key", style == .settings ? "Kept in the daemon's vault on this Mac, never shown again." : "") {
            VStack(alignment: style == .settings ? .trailing : .leading, spacing: 8) {
                keyState
                HStack(spacing: 8) {
                    SecureField("", text: $key, prompt: Text("API key"))
                        .textFieldStyle(.plain).font(SFont.ui(13))
                        .padding(.horizontal, 8).frame(width: style == .settings ? 200 : 260, height: 28).sField()
                        .accessibilityLabel("\(vendorLabel) API key")
                        .onSubmit(saveKey)
                    SButton(savingKey ? "Saving…" : "Save key", prominent: true) { saveKey() }
                        .disabled(!canSaveKey)
                        .fixedSize()
                    if vendorInfo?.hasKey == true, usesVendorKey {
                        SButton("Remove key…", destructive: true) { confirmRemove = true }
                            .fixedSize()
                    }
                }
            }
        } below: {
            if let problem = NativeEngineDraft.keyInputProblem(key) {
                message(problem, red: true)
            } else if let keyError {
                message(keyError.displayMessage, red: true)
            } else {
                fieldRefusal(.key)
            }
        }
    }

    @ViewBuilder
    private var keyState: some View {
        if let d = draft, !usesVendorKey, !d.secretId.isEmpty {
            Text("Uses the key stored as \(d.secretId)").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
        } else if let v = vendorInfo {
            HStack(spacing: 6) {
                Circle().fill(v.hasKey ? FStyle.hex(0x10B981) : FStyle.removed).frame(width: 7, height: 7)
                Text(v.hasKey ? "Key saved in the vault" : "No key")
                    .font(SFont.ui(12.5, .medium))
                    .foregroundStyle(v.hasKey ? SettingsColors.muted(scheme) : FStyle.removed)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var canSaveKey: Bool {
        !savingKey && draft != nil && vendorInfo != nil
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
                // Saved: the field is cleared, nothing of the key stays in this view.
                key = ""
                _ = ToastCenter.shared.show(.success, "\(vendorLabel) key saved")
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
                _ = ToastCenter.shared.show(.success, "\(vendorLabel) key removed")
                await loadVendors()
            } catch {
                keyError = error
            }
        }
    }

    // MARK: Cost

    private var costTaskId: String { "\(botId ?? "")|\(engine.isNative)|\(costLimitUsd ?? -1)" }

    private var costRow: some View {
        row("Today") {
            if let cost {
                Text(cost.line).font(SFont.ui(13)).foregroundStyle(cost.usd == nil ? FStyle.removed : SettingsColors.strong(scheme))
            } else if costFailed {
                Text("Today's spend could not be read").font(SFont.ui(13)).foregroundStyle(FStyle.removed)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func limitRow(_ limit: Double, save: @escaping (Int) async -> Bool) -> some View {
        row("Daily cost limit ($)", style == .settings ? "Whole dollars, at least $1. Turns stop once today's spend reaches it." : "") {
            HStack(spacing: 6) {
                Text("$").font(.system(size: 13)).foregroundStyle(SettingsColors.muted(scheme))
                BotNumberField(shown: BotSettingsPatch.dollarsText(limit), range: 1...1000,
                               label: "Daily cost limit in whole dollars", hint: "Enter whole dollars, at least $1.", save: save)
            }
        } below: {
            if let warning = NativeEngineDraft.costLimitWarning(limit) { message(warning, red: true) }
        }
    }

    // MARK: Loading

    private func loadVendors() async {
        do {
            vendors = try await store.nativeVendors()
            vendorsError = nil
        } catch {
            vendorsError = error
        }
        vendorsLoaded = true
    }

    private func loadCost() async {
        guard let botId, engine.isNative else { cost = nil; return }
        do {
            cost = try await store.botCost(botId: botId)
            costFailed = false
        } catch {
            cost = nil
            costFailed = true
        }
    }

    // MARK: Layout

    /// A refusal decided on its code, when it belongs under `field`.
    @ViewBuilder
    private func fieldRefusal(_ field: NativeEngineField) -> some View {
        if let refusal, refusal.engineField(nativeEngine: engine.isNative) == field {
            message(refusal.displayMessage, red: true)
        }
    }

    private func message(_ text: String, red: Bool) -> some View {
        Text(text).font(SFont.ui(12)).foregroundStyle(red ? FStyle.removed : SettingsColors.muted(scheme))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(text)
    }

    private func row<C: View>(_ title: String, _ detail: String = "", @ViewBuilder _ control: @escaping () -> C) -> some View {
        row(title, detail, control, below: { EmptyView() })
    }

    /// A settings row (title left, control right, message under the control) or a sheet field
    /// (title over the control, message under it).
    @ViewBuilder
    private func row<C: View, B: View>(_ title: String, _ detail: String = "", @ViewBuilder _ control: @escaping () -> C,
                                       @ViewBuilder below: @escaping () -> B) -> some View {
        switch style {
        case .settings:
            SRow(title, detail) {
                VStack(alignment: .trailing, spacing: 6) {
                    control()
                    below().frame(maxWidth: 360, alignment: .trailing).multilineTextAlignment(.trailing)
                }
            }
        case .sheet:
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                control()
                below()
            }
        }
    }
}
