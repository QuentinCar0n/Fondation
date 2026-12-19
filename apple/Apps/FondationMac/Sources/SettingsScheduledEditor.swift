import AppKit
import FondationKit
import SwiftUI

// Settings > Scheduled tasks : éditeur desktop de T3 (ScheduledTasksSettings.tsx, ScheduledTaskEditorForm,
// WebhookDeliveriesDialog). Les champs du protocole vont dans /api/schedules ; destination, espace de
// travail, horaire fixe / ponctuel, webhook et script de garde dans le KV "schedule.<id>.options"
// (module schedule_options de fondationd) ; la signature HMAC dans /api/schedules/{id}/webhook-signature ;
// le journal des requêtes dans /api/schedules/{id}/deliveries (module webhook_deliveries).

/// Options T3 d'une tâche, même forme JSON que `ScheduleOptions` côté Rust.
struct MacScheduleOptions: Codable, Equatable {
    struct Filter: Codable, Equatable, Identifiable {
        var id = UUID().uuidString
        var path = ""
        var op = "equals"
        var value = ""
        enum CodingKeys: String, CodingKey { case path, op, value }
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
            op = try c.decodeIfPresent(String.self, forKey: .op) ?? "equals"
            value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        }
    }
    struct Signature: Codable, Equatable { var header: String; var encoding: String; var prefix: String? }

    var threadMode = "new_thread"
    var threadId: String?
    var workspace = "worktree"
    var baseBranch: String?
    var checkoutPath: String?
    var mode = "interval"
    var timeOfDay = "09:00"
    var weekdays: [Int] = [0, 1, 2, 3, 4, 5, 6]
    var runAtMs: Int64?
    var maxDeliveryAgeMinutes: Int?
    var filters: [Filter] = []
    var replayKey = ""
    var coalesceKey = ""
    var coalesceWindowSecs: Int?
    var gateScript = ""
    var signature: Signature?
    /// Boîte de réception d'un bot au lieu d'un thread (`{"kind":"bot","botId":...}`) ; nil : réglages de thread.
    var destination: ScheduleDestinationDTO?

    static func key(_ id: String) -> String { "schedule.\(id).options" }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threadMode = try c.decodeIfPresent(String.self, forKey: .threadMode) ?? "new_thread"
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId)
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace) ?? "root"
        baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch)
        checkoutPath = try c.decodeIfPresent(String.self, forKey: .checkoutPath)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "interval"
        timeOfDay = try c.decodeIfPresent(String.self, forKey: .timeOfDay) ?? "09:00"
        weekdays = try c.decodeIfPresent([Int].self, forKey: .weekdays) ?? [0, 1, 2, 3, 4, 5, 6]
        runAtMs = try c.decodeIfPresent(Int64.self, forKey: .runAtMs)
        maxDeliveryAgeMinutes = try c.decodeIfPresent(Int.self, forKey: .maxDeliveryAgeMinutes)
        filters = try c.decodeIfPresent([Filter].self, forKey: .filters) ?? []
        replayKey = try c.decodeIfPresent(String.self, forKey: .replayKey) ?? ""
        coalesceKey = try c.decodeIfPresent(String.self, forKey: .coalesceKey) ?? ""
        coalesceWindowSecs = try c.decodeIfPresent(Int.self, forKey: .coalesceWindowSecs)
        gateScript = try c.decodeIfPresent(String.self, forKey: .gateScript) ?? ""
        signature = try c.decodeIfPresent(Signature.self, forKey: .signature)
        destination = try c.decodeIfPresent(ScheduleDestinationDTO.self, forKey: .destination)
    }

    /// Lecture KV : 404 donne les options par défaut d'une tâche protocole ; un échec réseau donne nil.
    @MainActor
    static func load(_ store: FondationStoreViewModel, _ id: String) async -> MacScheduleOptions?? {
        let (code, data) = await store.fetchKVStatus(key(id))
        if code == 404 { return .some(nil) }
        guard (200..<300).contains(code) else { return nil }
        return .some(try? JSONDecoder().decode(MacScheduleOptions.self, from: data))
    }
}

/// Libellés et calculs T3 (scheduledTasksSettings.logic.ts).
@MainActor
enum MacSchedule {
    static let weekdayOrder = [1, 2, 3, 4, 5, 6, 0]
    static let weekdayShort = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
    static let threadModes: [(String, String)] = [
        ("new_thread", "New thread each run"), ("continue", "One thread, same conversation"), ("fresh_session", "One thread, fresh session"),
    ]
    /// Liste « Destination » : les modes de thread de T3, plus la boîte de réception d'un bot.
    static let destinations: [(String, String)] = threadModes + [(ScheduleDestinationDTO.botKind, "A bot")]
    static let workspaces: [(String, String)] = [
        ("worktree", "Create a new worktree"), ("root", "Use the project checkout"), ("existing_worktree", "Use a specific checkout"),
    ]
    static let filterOps: [(String, String)] = [
        ("equals", "equals"), ("notEquals", "does not equal"), ("in", "is one of"), ("startsWith", "starts with"), ("exists", "exists"),
    ]
    static let deliveryLabels: [String: String] = [
        "dispatch_failed": "Run failed", "duplicate": "Duplicate", "coalesced": "Coalesced", "filtered": "Filtered",
        "rejected_signature": "Bad signature", "disabled": "Task paused", "rate_limited": "Rate limited", "expired": "Too old",
    ]

    static func time(_ hhmm: String) -> String {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        guard p.count == 2, let d = Calendar.current.date(bySettingHour: p[0], minute: p[1], second: 0, of: Date()) else { return hhmm }
        return d.formatted(date: .omitted, time: .shortened)
    }

    /// T3 scheduleLabel.
    static func label(_ t: ScheduledTask, _ o: MacScheduleOptions?) -> String {
        let mode = o?.mode ?? (t.cronExpr == "webhook" ? "webhook" : "interval")
        switch mode {
        case "webhook": return "On webhook"
        case "once":
            let d = Date(timeIntervalSince1970: Double(o?.runAtMs ?? 0) / 1000)
            return "Once, \(d.formatted(date: .abbreviated, time: .shortened))"
        case "fixed_time":
            let s = Set(o?.weekdays ?? []), at = time(o?.timeOfDay ?? "09:00")
            if s.count == 7 { return "Daily at \(at)" }
            if s == [1, 2, 3, 4, 5] { return "Weekdays at \(at)" }
            let days = weekdayOrder.filter { s.contains($0) }.map { Calendar.current.shortWeekdaySymbols[$0] }.joined(separator: ", ")
            return "\(days) at \(at)"
        default:
            return t.intervalSecs % 60 == 0 ? "Every \(t.intervalSecs / 60) min" : "Every \(t.intervalSecs) sec"
        }
    }

    /// Prochaine exécution, calculée comme le planificateur du daemon (nil : aucune prévue).
    static func nextRun(_ t: ScheduledTask, _ o: MacScheduleOptions?, now: Date = Date()) -> Date? {
        let mode = o?.mode ?? (t.cronExpr == "webhook" ? "webhook" : "interval")
        switch mode {
        case "webhook": return nil
        case "once":
            guard let ms = o?.runAtMs, t.lastRunAtMs.map({ $0 < ms }) ?? true else { return nil }
            return Date(timeIntervalSince1970: Double(ms) / 1000)
        case "fixed_time":
            guard let o, !o.weekdays.isEmpty else { return nil }
            let p = o.timeOfDay.split(separator: ":").compactMap { Int($0) }
            guard p.count == 2 else { return nil }
            let cal = Calendar.current
            for offset in 0..<8 {
                guard let day = cal.date(byAdding: .day, value: offset, to: now),
                      let at = cal.date(bySettingHour: p[0], minute: p[1], second: 0, of: day) else { continue }
                if at > now && o.weekdays.contains(cal.component(.weekday, from: at) - 1) { return at }
            }
            return nil
        default:
            guard t.intervalSecs > 0 else { return nil }
            let last = t.lastRunAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now
            return max(now, last.addingTimeInterval(Double(t.intervalSecs)))
        }
    }

    static func webhookURL(_ store: FondationStoreViewModel, _ t: ScheduledTask) -> String {
        store.baseURL.appendingPathComponent("api/hooks/\(t.webhookToken)").absoluteString
    }

    /// Requête JSON au daemon : code HTTP (0 : pas de réponse) et corps.
    static func request(_ store: FondationStoreViewModel, _ path: String, method: String, json: Any? = nil) async -> (Int, Data) {
        var req = URLRequest(url: store.baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 15
        if let json, let body = try? JSONSerialization.data(withJSONObject: json) {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return await DaemonClient.shared.statusAndData(for: req)
    }
}

/// Champ de formulaire T3 (`Field` : libellé, indice, contenu).
struct SchedField<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    var hint: String = ""
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(label).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                if !hint.isEmpty { Text(hint).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)) }
            }
            content()
        }
    }
}

// MARK: - Éditeur

struct ScheduledTaskEditorSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let task: ScheduledTask?
    let initialProject: String
    let onClose: () -> Void

    @State private var title = ""
    @State private var prompt = ""
    @State private var projectId = ""
    @State private var providerId = ""
    @State private var enabled = true
    @State private var intervalMinutes = "60"
    @State private var maxAgeText = ""
    @State private var windowText = ""
    @State private var o = MacScheduleOptions()
    @State private var loaded = false
    @State private var saving = false
    @State private var failure: (String, String)?
    @State private var threadQuery = ""
    @State private var threadOpen = false
    @State private var confirmRotate = false
    @State private var copied = false
    // [connect] Public relay URL of this task: hosted senders reach it while the Mac is offline.
    @State private var relayHook: (url: String, online: Bool)?
    @State private var relayCopied = false
    @State private var requireSignature = false
    @State private var sigHeader = "x-hub-signature-256"
    @State private var sigPrefix = "sha256="
    @State private var sigEncoding = "hex"
    @State private var sigSecret = ""
    /// SEC5 : secret généré par le démon, affiché une seule fois.
    @State private var generatedSecret: String?
    @State private var runAt = Date().addingTimeInterval(3600)
    @State private var timeMinutes = 9 * 60
    /// nil : liste en cours de chargement.
    @State private var bots: [(String, String)]?
    @State private var botsFailed = false

    private var live: ScheduledTask? { task.flatMap { t in store.schedules.first { $0.id == t.id } } ?? task }
    private var taskMissing: Bool { task != nil && loaded && !store.schedules.contains { $0.id == task?.id } }
    private var projects: [Project] { store.shell?.projects ?? [] }
    /// Choices of the Project picker: bot projects take only their bot's threads (Task 23). A
    /// task already saved on one keeps it listed, so its name still shows.
    private var projectChoices: [Project] { projects.filter { !$0.isBotProject || $0.id == task?.projectId } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(task == nil ? "New task" : "Edit task").font(.system(size: 16, weight: .semibold))
                Text("Run a prompt automatically on an interval, at a fixed time, once at a set date, or when a webhook is called.")
                    .font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider().opacity(0.5)
            ScrollView { form.padding(20) }
            Divider().opacity(0.5)
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton(saving ? "Saving…" : task == nil ? "Create task" : "Save task", prominent: true) { save() }
                    .disabled(saving || !store.isConnected || taskMissing)
            }
            .padding(16)
        }
        .frame(width: 560, height: 680)
        .alert(failure?.0 ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure?.1 ?? "") }
        .confirmationDialog("Rotate this webhook URL? The current URL stops working.", isPresented: $confirmRotate, titleVisibility: .visible) {
            Button("Rotate", role: .destructive) { rotate() }
        }
        .task { await loadDraft() }
        .task { await loadBots() }
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !store.isConnected {
                Text("Reconnect this environment before saving.").font(SFont.ui(13)).foregroundStyle(.red)
            }
            if taskMissing {
                Text("This scheduled task no longer exists.").font(SFont.ui(13)).foregroundStyle(.red)
            }
            SchedField(label: "Name") {
                STextField(placeholder: "e.g. Check for Sentry issues", text: $title, width: nil).accessibilityLabel("Name")
            }
            SchedField(label: "Project") {
                SPicker(value: Binding(get: { projectId }, set: { projectId = $0; o.threadId = nil }),
                        options: projectChoices.isEmpty ? [("", "Select a project")] : projectChoices.map { ($0.id, $0.name) },
                        width: 320, label: "Project")
            }
            destination
            if !toBot {
                SchedField(label: "Workspace") {
                    SPicker(value: $o.workspace, options: MacSchedule.workspaces, width: 320, label: "Workspace")
                }
            }
            if !toBot && o.workspace == "worktree" {
                SchedField(label: "Base branch") {
                    STextField(placeholder: projects.first { $0.id == projectId }?.defaultBranch ?? "Default branch",
                               text: Binding(get: { o.baseBranch ?? "" }, set: { o.baseBranch = $0.isEmpty ? nil : $0 }), width: 320, mono: true)
                        .accessibilityLabel("Base branch")
                }
            }
            if !toBot && o.workspace == "existing_worktree" {
                SchedField(label: "Checkout path") {
                    STextField(placeholder: "/path/to/checkout", text: Binding(get: { o.checkoutPath ?? "" }, set: { o.checkoutPath = $0 }), width: nil, mono: true)
                        .accessibilityLabel("Checkout path")
                }
            }
            SchedField(label: "Prompt") {
                STextArea(placeholder: "What should the agent do each time this runs?", text: $prompt, height: 110, label: "Prompt")
            }
            if !toBot {
                SchedField(label: "Model") {
                    SPicker(value: $providerId, options: store.providers.isEmpty ? [("", "No models available")] : store.providers.map { ($0.instanceId, $0.label) },
                            width: 320, label: "Model")
                }
            }
            schedule
            if o.mode != "webhook" {
                SchedField(label: "Gate script", hint: "optional") {
                    STextField(placeholder: "test -n \"$(git status --porcelain)\"", text: $o.gateScript, width: nil, mono: true).accessibilityLabel("Gate script")
                }
                SMuted("Runs before each scheduled run. The agent starts only if it exits 0.")
            }
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enabled").font(SFont.ui(13, .medium))
                    SMuted("Disabled tasks stay saved but do not run.")
                }
                Spacer()
                SSwitch(isOn: $enabled, label: "Enabled")
            }
        }
        .disabled(saving)
    }

    /// Destination « A bot » : chaque exécution va dans la boîte de réception du bot, sans thread.
    private var toBot: Bool { o.destination?.isBot == true }

    private var botOptions: [(String, String)] {
        if botsFailed { return [("", "Could not load bots")] }
        guard let bots else { return [("", "Loading bots…")] }
        return bots.isEmpty ? [("", "No bots yet")] : bots
    }

    /// Liste des bots à part : un /api/bots lent ne retarde pas le brouillon.
    private func loadBots() async {
        if bots != nil && !botsFailed { return }
        bots = nil
        botsFailed = false
        let list = await store.loadBots()?.map { ($0.id, $0.name) }
        guard !Task.isCancelled else { return }
        bots = list ?? []
        botsFailed = list == nil
    }

    private var destinationChoice: Binding<String> {
        Binding(get: { toBot ? ScheduleDestinationDTO.botKind : o.threadMode }, set: { v in
            if v == ScheduleDestinationDTO.botKind {
                o.destination = .bot(o.destination?.botId ?? bots?.first?.0)
            } else {
                o.destination = nil
                o.threadMode = v
                if v == "new_thread" { o.threadId = nil }
            }
        })
    }

    // T3 ScheduledTaskDestinationField.
    private var destination: some View {
        let threads = (store.shell?.activeThreads ?? []).filter { $0.projectId == projectId }
        let matches = threads.filter { threadQuery.isEmpty || $0.title.localizedCaseInsensitiveContains(threadQuery) }
        let current = o.threadId.flatMap { id in threads.first { $0.id == id } }
        let detail: String = {
            if o.threadMode == "new_thread" { return "Each run starts a new thread with the workspace and model below." }
            if o.threadId == nil {
                return o.threadMode == "continue"
                    ? "The first run starts a thread with the workspace and model below. Later runs continue that conversation."
                    : "The first run starts a thread with the workspace and model below. Later runs post there, each in a fresh session without earlier runs' context."
            }
            return o.threadMode == "continue"
                ? "Each run continues this conversation, in its workspace and with its current model."
                : "Each run starts a fresh session in this thread, without earlier runs' context."
        }()
        return SchedField(label: "Destination") {
            SPicker(value: destinationChoice, options: MacSchedule.destinations, width: 320, label: "Destination")
            if toBot {
                SPicker(value: Binding(get: { o.destination?.botId ?? "" }, set: { o.destination = .bot($0) }),
                        options: botOptions,
                        width: 320, label: "Bot")
                SMuted("Each run goes to the bot's inbox. The bot works on it in its own thread.")
                if o.mode == "webhook" { SMuted("Requests to this URL become tasks for the bot. Each action needs your approval.") }
            } else if o.threadMode != "new_thread" {
                Button { threadOpen.toggle() } label: {
                    SDropdownLabel(text: current.map { $0.title.isEmpty ? "Untitled thread" : $0.title } ?? "First run starts it", width: 320, icon: "message-square-text")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Destination thread")
                .popover(isPresented: $threadOpen, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        STextField(placeholder: "Search all threads...", text: $threadQuery, width: 280).accessibilityLabel("Search threads")
                        if matches.isEmpty {
                            Text("No threads found.").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme)).padding(6)
                        }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(matches) { t in
                                    Button { o.threadId = t.id; threadOpen = false; threadQuery = "" } label: {
                                        Text(t.title.isEmpty ? "Untitled thread" : t.title).font(SFont.ui(13)).lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxHeight: 260)
                    }
                    .padding(10).frame(width: 300)
                }
            }
            if !toBot {
                SMuted(detail)
                if o.threadMode != "new_thread" { SMuted("Deleting the thread also deletes this task.") }
            }
        }
    }

    // T3 : bascule « Schedule type » puis le détail du mode choisi.
    @ViewBuilder private var schedule: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let t = task, (o.mode == "interval"), t.intervalSecs > 0, t.intervalSecs < 60 {
                SMuted("This task uses a legacy interval below one minute. Saving updates it to at least one minute.")
            }
            HStack {
                Text("Schedule").font(SFont.ui(13, .medium))
                Spacer()
                Picker("Schedule type", selection: Binding(get: { o.mode }, set: { setMode($0) })) {
                    Text("At a time").tag("fixed_time")
                    Text("Once").tag("once")
                    Text("Every interval").tag("interval")
                    Text("On webhook").tag("webhook")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityLabel("Schedule type")
            }
            switch o.mode {
            case "webhook":
                // Politique gérée : « <org>'s policy does not allow webhook tasks. »
                ManagedPolicyNote("webhookTasks", base: store.baseURL)
                webhook
            case "once":
                HStack(spacing: 8) {
                    Text("Run on").font(SFont.ui(13))
                    DatePicker("Run on", selection: $runAt).labelsHidden().datePickerStyle(.field)
                }
            case "fixed_time":
                HStack(spacing: 8) {
                    Text("Run at").font(SFont.ui(13))
                    STimeField(minutes: $timeMinutes)
                    Text(TimeZone.current.abbreviation() ?? "").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    Text("on").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    HStack(spacing: 2) {
                        ForEach(MacSchedule.weekdayOrder, id: \.self) { d in
                            let on = o.weekdays.contains(d)
                            Button {
                                if on { if o.weekdays.count > 1 { o.weekdays.removeAll { $0 == d } } } else { o.weekdays.append(d) }
                            } label: {
                                Text(MacSchedule.weekdayShort[d]).font(SFont.ui(12, .medium))
                                    .frame(width: 28, height: 26)
                                    .background(on ? SettingsColors.strong(scheme).opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(SettingsColors.fieldBorder(scheme)))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Calendar.current.weekdaySymbols[d])
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    .accessibilityLabel("Days to run")
                }
            default:
                HStack(spacing: 8) {
                    Text("Run every").font(SFont.ui(13))
                    STextField(placeholder: "60", text: $intervalMinutes, width: 80).accessibilityLabel("Run every")
                    Text((Double(intervalMinutes) ?? 0) == 1 ? "minute" : "minutes").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                }
            }
        }
    }

    @ViewBuilder private var webhook: some View {
        webhookBody.task(id: live?.webhookToken) {
            guard let t = live, let st = await AccountStore.daemonCloudStatus(daemon: store.baseURL),
                  let wh = st["webhooks"] as? [String: Any], let base = wh["relay_base"] as? String else { relayHook = nil; return }
            relayHook = ("\(base)/\(t.webhookToken)", (st["relay"] as? String) == "online")
        }
    }

    @ViewBuilder private var webhookBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            // T3 WebhookEndpointField.
            if let t = live, task != nil {
                HStack(spacing: 6) {
                    Text(MacSchedule.webhookURL(store, t)).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).sField()
                        .accessibilityLabel("Webhook URL")
                    SButton(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(MacSchedule.webhookURL(store, t), forType: .string)
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    }
                    SButton("Rotate") { confirmRotate = true }
                }
                if let r = relayHook {
                    HStack(spacing: 6) {
                        Text(r.url).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).sField()
                            .accessibilityLabel("Fondation Connect webhook URL")
                        SButton(relayCopied ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(r.url, forType: .string)
                            relayCopied = true
                            Task { try? await Task.sleep(for: .seconds(1.5)); relayCopied = false }
                        }
                    }
                    SMuted(r.online
                           ? "Public URL through Fondation Connect. While this Mac is offline the relay keeps requests sealed for 24 hours and replays them in order."
                           : "Fondation Connect is unreachable right now, so a hosted agent can use this URL after the tunnel recovers: \(r.url)")
                }
            } else {
                SMuted("The URL appears after you save.")
            }
            SMuted("Each request runs the prompt. Use {{body.path}}, {{headers.name}}, {{query.name}}, {{body}} or {{request}} in the prompt; only what it names reaches the agent.")
            SchedField(label: "Skip requests older than", hint: "minutes, optional") {
                STextField(placeholder: "Run every request", text: $maxAgeText, width: 180).accessibilityLabel("Skip requests older than")
            }
            filters
            SchedField(label: "Duplicate request key", hint: "template, optional") {
                STextField(placeholder: "{{headers.delivery-id}}", text: $o.replayKey, width: nil, mono: true).accessibilityLabel("Duplicate request key")
            }
            SMuted("Requests with the same key run only once within 7 days.")
            HStack(alignment: .top, spacing: 12) {
                SchedField(label: "Coalesce key", hint: "template, optional") {
                    STextField(placeholder: "{{body.id}}", text: $o.coalesceKey, width: 240, mono: true).accessibilityLabel("Coalesce key")
                }
                SchedField(label: "Coalesce window", hint: "seconds, 10–3600") {
                    STextField(placeholder: "120", text: $windowText, width: 120).accessibilityLabel("Coalesce window")
                }
            }
            SMuted("Coalescing runs the latest payload once when the window from the first delivery closes. Empty keys run normally.")
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Require signature").font(SFont.ui(13, .medium))
                    SMuted("Reject requests without a valid HMAC-SHA256 signature of the body.")
                }
                Spacer()
                SSwitch(isOn: $requireSignature, label: "Require signature")
            }
            if relayHook != nil && o.signature == nil {
                SMuted("Requests to the public URL are refused until this task requires a signature. Generate a secret to keep them running.")
            }
            if let t = live, task != nil {
                webhookSecretGenerator(t.id)
            }
            if requireSignature {
                HStack(alignment: .top, spacing: 12) {
                    SchedField(label: "Header") { STextField(placeholder: "x-hub-signature-256", text: $sigHeader, width: 200, mono: true).accessibilityLabel("Header") }
                    SchedField(label: "Prefix") { STextField(placeholder: "None", text: $sigPrefix, width: 110, mono: true).accessibilityLabel("Prefix") }
                    SchedField(label: "Encoding") { SPicker(value: $sigEncoding, options: [("hex", "hex"), ("base64", "base64")], width: 110, label: "Encoding") }
                }
                SchedField(label: "Secret") {
                    SecureField(o.signature != nil ? "Unchanged" : "Shared secret", text: $sigSecret)
                        .textFieldStyle(.plain).font(SFont.ui(14)).padding(.horizontal, 11).frame(height: 28).sField()
                        .accessibilityLabel("Secret")
                }
            }
        }
    }

    /// SEC5 : secret Fondation généré par le démon, montré une fois (signature sur
    /// « {timestamp}.{body} », horodatage à 5 minutes près).
    @ViewBuilder private func webhookSecretGenerator(_ id: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            SButton(o.signature?.header == "x-fondation-signature" ? "New secret" : "Generate secret") {
                Task { await generateSecret(id) }
            }
            SMuted("Send x-fondation-timestamp (unix seconds) and x-fondation-signature: sha256= followed by the hex HMAC-SHA256 of \"timestamp.body\". Requests more than 5 minutes old are refused.")
        }
        if let secret = generatedSecret {
            HStack(spacing: 6) {
                Text(secret).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).sField()
                    .accessibilityLabel("Webhook signing secret")
                SButton("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(secret, forType: .string)
                }
            }
            SMuted("Shown once. Copy it into the sender now; it cannot be read again.")
        }
    }

    private func generateSecret(_ id: String) async {
        let (code, data) = await MacSchedule.request(store, "api/schedules/\(id)/webhook-secret", method: "POST")
        guard (200..<300).contains(code),
              let v = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let secret = v["secret"] as? String else {
            failure = ("Could not generate a secret", "The environment did not answer.")
            return
        }
        generatedSecret = secret
        let sig = MacScheduleOptions.Signature(header: "x-fondation-signature", encoding: "hex", prefix: "sha256=")
        o.signature = sig
        requireSignature = true
        sigHeader = sig.header; sigEncoding = sig.encoding; sigPrefix = "sha256="; sigSecret = ""
    }

    // T3 WebhookFiltersField.
    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Filters").font(SFont.ui(13, .medium))
                Spacer()
                if o.filters.count < 8 { SSmallButton("Add filter", icon: "plus") { o.filters.append(.init()) } }
            }
            ForEach(Array(o.filters.enumerated()), id: \.element.id) { i, f in
                HStack(spacing: 6) {
                    STextField(placeholder: "body.action", text: filterBinding(f.id, \.path), width: 160, mono: true)
                        .accessibilityLabel("Filter \(i + 1) path")
                    SPicker(value: filterBinding(f.id, \.op), options: MacSchedule.filterOps, width: 130, label: "Filter \(i + 1) test")
                    if f.op != "exists" {
                        STextField(placeholder: f.op == "in" ? "opened, reopened" : "opened", text: filterBinding(f.id, \.value), width: nil)
                            .accessibilityLabel("Filter \(i + 1) value")
                    }
                    Button { o.filters.removeAll { $0.id == f.id } } label: { LucideIcon(name: "trash-2", size: 14) }
                        .buttonStyle(.plain).accessibilityLabel("Remove filter \(i + 1)")
                }
            }
            if !o.filters.isEmpty {
                SMuted("Runs only when every filter matches. Other requests are logged as filtered. Separate “is one of” values with commas; a value can't contain a comma.")
            }
        }
    }

    private func filterBinding(_ id: String, _ kp: WritableKeyPath<MacScheduleOptions.Filter, String>) -> Binding<String> {
        Binding(get: { o.filters.first { $0.id == id }?[keyPath: kp] ?? "" },
                set: { v in if let k = o.filters.firstIndex(where: { $0.id == id }) { o.filters[k][keyPath: kp] = v } })
    }

    private func setMode(_ m: String) {
        if m == "webhook" && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prompt = "A webhook request arrived:\n\n{{request}}\n\nDecide what it needs and act on it."
        }
        o.mode = m
    }

    private func loadDraft() async {
        guard !loaded else { return }
        if let t = task {
            title = t.title; prompt = t.prompt; projectId = t.projectId; providerId = t.providerInstanceId; enabled = t.enabled
            intervalMinutes = t.intervalSecs <= 0 ? "60" : t.intervalSecs % 60 == 0 ? String(t.intervalSecs / 60) : String(format: "%g", Double(t.intervalSecs) / 60)
            switch await MacScheduleOptions.load(store, t.id) {
            case .some(.some(let saved)): o = saved
            case .some(.none): o.mode = t.cronExpr == "webhook" ? "webhook" : "interval"; o.workspace = "root"
            case .none: failure = ("Could not load scheduled tasks", "The environment did not answer. Try again.")
            }
        } else {
            let userFirst = projects.first { !$0.isBotProject }?.id ?? ""
            projectId = initialProject.isEmpty || isBotProject(initialProject) ? userFirst : initialProject
            providerId = store.settings?.defaultProviderInstanceId ?? store.providers.first?.instanceId ?? ""
            o.mode = "fixed_time"
        }
        maxAgeText = o.maxDeliveryAgeMinutes.map(String.init) ?? ""
        windowText = o.coalesceWindowSecs.map(String.init) ?? ""
        if let s = o.signature { requireSignature = true; sigHeader = s.header; sigEncoding = s.encoding; sigPrefix = s.prefix ?? "" }
        if let ms = o.runAtMs { runAt = Date(timeIntervalSince1970: Double(ms) / 1000) }
        let p = o.timeOfDay.split(separator: ":").compactMap { Int($0) }
        if p.count == 2 { timeMinutes = p[0] * 60 + p[1] }
        loaded = true
    }

    /// Règles de T3 (ScheduledTaskEditorForm.save) dans le même ordre.
    private func save() {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines), text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saving, store.isConnected, !taskMissing else { return }
        guard !name.isEmpty, !text.isEmpty, !projectId.isEmpty, toBot || !providerId.isEmpty else {
            failure = ("Scheduled task is incomplete", toBot ? "Add a title, prompt, and project." : "Add a title, prompt, project, and model."); return
        }
        if toBot && (o.destination?.botId ?? "").isEmpty {
            failure = ("Choose a bot", "Pick the bot that receives each run."); return
        }
        o.timeOfDay = String(format: "%02d:%02d", timeMinutes / 60, timeMinutes % 60)
        o.runAtMs = o.mode == "once" ? Int64(runAt.timeIntervalSince1970 * 1000) : o.runAtMs
        let minutes = Double(intervalMinutes) ?? 0
        if o.mode == "interval" && minutes < 1 { failure = ("Invalid interval", "Intervals must be at least 1 minute."); return }
        if o.mode == "webhook" {
            if let bad = o.filters.firstIndex(where: { $0.path.trimmingCharacters(in: .whitespaces).isEmpty || ($0.op != "exists" && $0.value.trimmingCharacters(in: .whitespaces).isEmpty) }) {
                failure = ("Invalid filter", "Filter \(bad + 1) needs a path and, except for exists, a value."); return
            }
            let age = maxAgeText.trimmingCharacters(in: .whitespaces)
            if age.isEmpty { o.maxDeliveryAgeMinutes = nil } else if let m = Int(age), (1...1440).contains(m) { o.maxDeliveryAgeMinutes = m } else {
                failure = ("Invalid webhook settings", "Enter whole minutes from 1 to 1440, or leave it blank."); return
            }
            let w = windowText.trimmingCharacters(in: .whitespaces)
            if w.isEmpty { o.coalesceWindowSecs = nil } else if let s = Int(w), (10...3600).contains(s) { o.coalesceWindowSecs = s } else {
                failure = ("Invalid webhook settings", "The coalesce window must be whole seconds from 10 to 3600, or blank."); return
            }
            for k in [o.replayKey, o.coalesceKey] where !k.trimmingCharacters(in: .whitespaces).isEmpty && !k.contains("{{") {
                failure = ("Invalid webhook settings", "Each dedupe key must contain a valid request placeholder."); return
            }
            if requireSignature && (sigHeader.trimmingCharacters(in: .whitespaces).isEmpty || (o.signature == nil && sigSecret.trimmingCharacters(in: .whitespaces).isEmpty)) {
                failure = ("Signing secret is required", "Enter the signature header and secret."); return
            }
        }
        if !toBot && o.workspace == "existing_worktree" && (o.checkoutPath ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            failure = ("Checkout path is required", "Enter the path of the checkout to run in."); return
        }
        saving = true
        let id = task?.id ?? "sch_\(UUID().uuidString.prefix(8).lowercased())"
        var json: [String: Any] = [
            "id": id, "project_id": projectId, "title": name, "prompt": text, "provider_instance_id": providerId,
            "runtime_mode": task?.runtimeMode ?? "auto",
            "interval_secs": o.mode == "interval" ? max(60, Int(minutes * 60)) : 0,
            "enabled": enabled,
            "webhook_token": task?.webhookToken ?? "whk_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased())",
            "run_count": task?.runCount ?? 0,
        ]
        json["cron_expr"] = o.mode == "webhook" ? "webhook" : NSNull()
        if let l = task?.lastRunAtMs { json["last_run_at_ms"] = l }
        if let l = task?.lastThreadId { json["last_thread_id"] = l }
        let opts = o, wantSig = o.mode == "webhook" && requireSignature, hadSig = o.signature != nil
        let sig: [String: Any] = ["header": sigHeader.trimmingCharacters(in: .whitespaces), "encoding": sigEncoding, "prefix": sigPrefix, "secret": sigSecret]
        let secretGiven = !sigSecret.trimmingCharacters(in: .whitespaces).isEmpty
        Task {
            // Options d'abord : le planificateur lit le mode avant le premier tick.
            let optsOK = await store.putKV(MacScheduleOptions.key(id), json: (try? JSONEncoder().encode(opts)) ?? Data())
            let (code, body) = await MacSchedule.request(store, "api/schedules", method: "POST", json: json)
            var ok = optsOK && (200..<300).contains(code)
            if ok && wantSig && (secretGiven || !hadSig) {
                ok = (200..<300).contains(await MacSchedule.request(store, "api/schedules/\(id)/webhook-signature", method: "PUT", json: sig).0)
            } else if ok && !wantSig && hadSig {
                _ = await MacSchedule.request(store, "api/schedules/\(id)/webhook-signature", method: "DELETE")
            }
            await store.refreshAdminData()
            saving = false
            if ok { onClose() } else {
                let detail = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                failure = ("Could not save scheduled task", detail.isEmpty ? "The environment did not answer." : detail)
            }
        }
    }

    private func rotate() {
        guard let t = live else { return }
        Task {
            let (code, _) = await MacSchedule.request(store, "api/schedules/\(t.id)/rotate-webhook", method: "POST")
            await store.refreshAdminData()
            if !(200..<300).contains(code) { failure = ("Could not rotate webhook URL", "The environment did not answer.") }
        }
    }
}

// MARK: - Livraisons webhook

struct WebhookDeliverySummary: Decodable, Identifiable, Equatable {
    let id: String
    let receivedAt: String
    let method: String
    let outcome: String
    let signatureVerified: Bool
    var pendingWindow: Bool? = nil
    let missingFields: [String]
    let error: String?
}

struct WebhookDeliveryDetail: Decodable, Equatable {
    let id: String
    let receivedAt: String
    let method: String
    let outcome: String
    let signatureVerified: Bool
    var pendingWindow: Bool? = nil
    let missingFields: [String]
    let error: String?
    let query: String
    let headers: [String: String]
    let body: String
    let bodyTruncated: Bool
    let renderedPrompt: String?
}

/// T3 WebhookDeliveriesDialog : requêtes récentes, puis le détail d'une requête.
struct WebhookDeliveriesSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let task: ScheduledTask
    let onClose: () -> Void
    @State private var list: [WebhookDeliverySummary]?
    @State private var selected: String?
    @State private var detail: WebhookDeliveryDetail?
    @State private var error: String?

    static func label(_ outcome: String, pending: Bool) -> String {
        if outcome == "accepted" { return pending ? "Opened window" : "Ran" }
        return MacSchedule.deliveryLabels[outcome] ?? outcome.replacingOccurrences(of: "_", with: " ")
    }
    private static func date(_ iso: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    }
    private func when(_ iso: String) -> String { Self.date(iso).map { T3.relative(Int64($0.timeIntervalSince1970 * 1000)) } ?? iso }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if selected != nil { SButton("Back") { selected = nil; detail = nil } }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Deliveries · \(task.title)").font(.system(size: 16, weight: .semibold))
                    SMuted("Recent requests to this task's webhook URL.")
                }
                Spacer()
                SButton("Refresh") { Task { await reload() } }
                SButton("Close") { onClose() }
            }
            if let error { Text(error).font(SFont.ui(13)).foregroundStyle(.red) }
            ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
        }
        .padding(20)
        .frame(width: 640, height: 520)
        .task { await reload() }
        .onChange(of: selected) { _, id in Task { await loadDetail(id) } }
    }

    @ViewBuilder private var content: some View {
        if selected != nil {
            if let d = detail {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        badge(d.outcome, pending: d.pendingWindow == true)
                        Text("\(d.method) · \(when(d.receivedAt))").font(SFont.ui(13))
                        if d.signatureVerified { Text("Signature verified").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme)) }
                    }
                    // « filtered » et « coalesced » expliquent l'issue, ce ne sont pas des erreurs.
                    if let e = d.error { Text(e).font(SFont.ui(13)).foregroundStyle(["filtered", "coalesced"].contains(d.outcome) ? SettingsColors.muted(scheme) : .red) }
                    block(d.pendingWindow == true ? "Scheduled run" : "Prompt sent to the agent",
                          d.renderedPrompt ?? (d.pendingWindow == true ? "Run scheduled when the window closes; no run started yet." : "No run was started for this request."))
                    if !d.missingFields.isEmpty { SMuted("Empty placeholders: \(d.missingFields.joined(separator: ", "))") }
                    block("Headers", d.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n"))
                    if !d.query.isEmpty { block("Query", d.query) }
                    block(d.bodyTruncated ? "Body (truncated)" : "Body", d.body.isEmpty ? "(empty)" : d.body)
                }
            } else {
                SMuted("Loading delivery…")
            }
        } else if let list {
            if list.isEmpty {
                SMuted("No requests yet.")
            } else {
                VStack(spacing: 0) {
                    ForEach(list) { d in
                        Button { selected = d.id } label: {
                            HStack(spacing: 8) {
                                badge(d.outcome, pending: d.pendingWindow == true)
                                Text(d.method).font(SFont.ui(13))
                                Text(when(d.receivedAt)).font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
                                if let e = d.error { Text(e).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1) }
                                Spacer()
                            }
                            .padding(.vertical, 7).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().opacity(0.4)
                    }
                }
            }
        } else {
            SMuted("Loading deliveries…")
        }
    }

    private func badge(_ outcome: String, pending: Bool) -> some View {
        let bad = ["dispatch_failed", "rejected_signature", "rate_limited"].contains(outcome)
        let good = outcome == "accepted"
        return Text(Self.label(outcome, pending: pending)).font(SFont.ui(11.5, .medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(bad ? Color.red : good ? Color.green : SettingsColors.strong(scheme))
            .background((bad ? Color.red : good ? Color.green : SettingsColors.muted(scheme)).opacity(0.12), in: Capsule())
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10).sField()
        }
    }

    private func reload() async {
        if let id = selected { await loadDetail(id); return }
        let (code, data) = await MacSchedule.request(store, "api/schedules/\(task.id)/deliveries", method: "GET")
        struct R: Decodable { let deliveries: [WebhookDeliverySummary] }
        if (200..<300).contains(code), let r = try? JSONDecoder().decode(R.self, from: data) { list = r.deliveries; error = nil }
        else if list == nil { error = "Could not load deliveries." }
    }

    private func loadDetail(_ id: String?) async {
        guard let id else { return }
        let (code, data) = await MacSchedule.request(store, "api/schedules/\(task.id)/deliveries/\(id)", method: "GET")
        struct R: Decodable { let delivery: WebhookDeliveryDetail }
        if (200..<300).contains(code), let r = try? JSONDecoder().decode(R.self, from: data) { detail = r.delivery; error = nil }
        else { error = "Could not load delivery." }
    }
}
