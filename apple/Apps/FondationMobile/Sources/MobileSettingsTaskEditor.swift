import SwiftUI
import UIKit
import FondationKit

// Éditeur de tâche planifiée, sur le modèle de T3 iOS (SettingsScheduledTasksRouteScreen.tsx,
// ScheduledTaskPickerScreens.tsx, ScheduledTaskPromptField.tsx). Les champs du protocole
// (nom, prompt, projet, modèle, intervalle, webhook) vont dans /api/schedules ; le reste
// (destination, espace de travail, horaire fixe, webhook, script de garde) dans le KV
// "schedule.<id>.options", lu par le module schedule_options de fondationd.

/// Options T3 d'une tâche, même forme JSON que ScheduleOptions côté Rust.
struct MSTaskOptions: Codable, Equatable {
    struct Filter: Codable, Equatable, Identifiable {
        var id = UUID().uuidString
        var path = ""
        var op = "equals"
        var value = ""
        enum CodingKeys: String, CodingKey { case path, op, value }
    }
    var threadMode = "new_thread"
    var threadId: String?
    var workspace = "worktree"
    var baseBranch: String?
    var checkoutPath: String?
    var mode = "fixed_time"
    var timeOfDay = "09:00"
    var weekdays: [Int] = [0, 1, 2, 3, 4, 5, 6]
    var runAtMs: Int64?
    var maxDeliveryAgeMinutes: Int?
    var filters: [Filter] = []
    var replayKey = ""
    var coalesceKey = ""
    var coalesceWindowSecs: Int?
    var gateScript = ""
    /// Contrôle de signature réglé sur le bureau ou le web (T3 schedule.signature). Gardé tel quel à l'enregistrement.
    struct Signature: Codable, Equatable { var header: String; var encoding: String; var prefix: String? }
    var signature: Signature?
    /// Boîte de réception d'un bot au lieu d'un thread (`{"kind":"bot","botId":...}`) ; nil : réglages de thread.
    var destination: ScheduleDestinationDTO?

    static func key(_ id: String) -> String { "schedule.\(id).options" }

    @MainActor
    static func load(_ store: FondationStoreViewModel, _ id: String) async -> MSTaskOptions? {
        guard let d = await store.fetchKV(key(id)) else { return nil }
        return try? JSONDecoder().decode(MSTaskOptions.self, from: d)
    }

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
}

extension MSTaskOptions.Filter {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        op = try c.decodeIfPresent(String.self, forKey: .op) ?? "equals"
        value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
    }
}

/// Libellés T3 (THREAD_MODE_LABELS, WEBHOOK_FILTER_OPS, jours).
enum MSTaskText {
    static let threadModes: [(String, String)] = [("new_thread", "New thread each run"), ("continue", "One thread, same conversation"), ("fresh_session", "One thread, fresh session")]
    /// « Runs go to » : les modes de thread de T3, plus la boîte de réception d'un bot.
    static let destinations: [(String, String)] = threadModes + [(ScheduleDestinationDTO.botKind, "A bot")]
    static let filterOps: [(String, String)] = [("equals", "equals"), ("notEquals", "does not equal"), ("in", "is one of"), ("startsWith", "starts with"), ("exists", "exists")]
    static let days: [Int] = [1, 2, 3, 4, 5, 6, 0]
    static func dayLabel(_ i: Int) -> String { Calendar.current.shortWeekdaySymbols[i] }
    static func repeatLabel(_ w: [Int]) -> String {
        let s = Set(w)
        if s.count == 7 { return "Every day" }
        if s == [1, 2, 3, 4, 5] { return "Weekdays" }
        if s.isEmpty { return "Never" }
        return days.filter { s.contains($0) }.map(dayLabel).joined(separator: ", ")
    }
    static func time(_ hhmm: String) -> String {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        guard p.count == 2, let d = Calendar.current.date(bySettingHour: p[0], minute: p[1], second: 0, of: Date()) else { return hhmm }
        return d.formatted(date: .omitted, time: .shortened)
    }
    static func describe(_ t: ScheduledTask, _ o: MSTaskOptions?) -> String {
        guard let o else { return MSSchedule.describe(t) }
        switch o.mode {
        case "webhook": return "On webhook"
        case "fixed_time": return "\(repeatLabel(o.weekdays)) at \(time(o.timeOfDay))"
        case "once":
            let d = Date(timeIntervalSince1970: Double(o.runAtMs ?? 0) / 1000)
            return "Once, \(d.formatted(date: .abbreviated, time: .omitted)) at \(d.formatted(date: .omitted, time: .shortened))"
        default: return MSSchedule.describe(t)
        }
    }
}

struct MobileSettingsTaskEditor: View {
    @Bindable var store: FondationStoreViewModel
    let task: ScheduledTask?
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var prompt = ""
    @State private var projectId = ""
    @State private var providerId = ""
    @State private var enabled = true
    @State private var intervalMinutes = "60"
    @State private var o = MSTaskOptions()
    @State private var baseline: String?
    @State private var loaded = false
    @State private var saving = false
    @State private var alert: (String, String)?
    @State private var confirmDiscard = false
    @State private var timeOpen = false
    @State private var runAtOpen: String?
    @State private var pickingThread = false
    @State private var pickingBranch = false // [ios-screens]
    @State private var confirmRotate = false
    @State private var rotating = false
    @State private var copied = false
    /// Saisie brute de « Skip requests older than » : T3 parseMaxDeliveryAge la valide à l'enregistrement.
    @State private var maxAgeText = ""
    /// T3 taskMissing : la tâche éditée n'est plus dans la liste de l'environnement.
    @State private var taskMissing = false
    /// Bots de l'environnement (id, nom), lus sur /api/bots pour la destination « A bot ».
    /// nil : liste en cours de chargement.
    @State private var bots: [(String, String)]?
    @State private var botsFailed = false
    static let maxDeliveryAgeMinutes = 24 * 60

    private var snapshot: String {
        let opts = (try? JSONEncoder().encode(o)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return [title, prompt, projectId, providerId, String(enabled), intervalMinutes, maxAgeText, opts].joined(separator: "\u{1}")
    }
    private var hasChanges: Bool { baseline != nil && baseline != snapshot }
    private var liveTask: ScheduledTask? { task.flatMap { t in store.schedules.first { $0.id == t.id } } ?? task }
    private var threadLabel: String {
        guard let id = o.threadId else { return "First run starts it" }
        let t = store.shell?.activeThreads.first { $0.id == id }
        return t.map { $0.title.isEmpty ? "Untitled thread" : $0.title } ?? "Untitled thread"
    }

    /// T3 offersOnce : l'environnement annonce `oneTimeSchedules`, ou la tâche est déjà ponctuelle.
    private var offersOnce: Bool {
        store.shell?.environment.capabilities?.contains("oneTimeSchedules") == true || savedMode == "once"
    }
    @State private var savedMode: String?
    /// T3 webhookDenial : la politique gérée interdit les tâches webhook.
    private var webhookDenial: String? { MSManagedPolicy.shared.denial("webhookTasks") }
    private var environmentUnavailable: Bool { !store.isConnected }
    private var newTaskBlocked: String? {
        guard task == nil else { return nil }
        if !store.isConnected { return "Connect an environment to create a scheduled task." }
        if let pid = MSFilter.shared.projectId, store.shell?.projects.contains(where: { $0.id == pid }) != true {
            return "No environments match the current filters. Change the filters to create a task."
        }
        return nil
    }

    var body: some View {
        // Chaîne découpée en étapes : chaque fonction est vérifiée séparément (temps de type-check Xcode 26).
        alerts(chrome(content))
    }

    @ViewBuilder private var content: some View {
        if let blocked = newTaskBlocked {
            MSPage { MSNote(blocked) }
        } else {
            page
        }
    }

    private var page: some View {
        MSPage(spacing: 21) {
            if taskMissing {
                Text("This task no longer exists.").font(MSType.body).foregroundStyle(T3M.danger).padding(.horizontal, MSMetrics.hig.textInset)
            }
            if environmentUnavailable {
                Text("This environment is disconnected. Reconnect before saving.").font(MSType.body).foregroundStyle(T3M.danger).padding(.horizontal, MSMetrics.hig.textInset)
            }
            MSSection { MSRowLayout(icon: "laptopcomputer", label: "Runs on", detail: msHostLabel(store)) }
            taskSection
            contextSection
            destinationSection
            if !toBot { workspaceSection }
            MSSection("Schedule", footer: o.mode == "fixed_time" ? "Uses the environment's time zone." : nil,
                      info: o.mode == "webhook" ? Self.webhookInfo : Self.scheduleInfo) { scheduleRows }
            saveButton
        }
    }

    private var taskSection: some View {
        MSSection("Task") {
            msField("Name", text: $title, placeholder: "Check for issues")
            MSSeparator()
            VStack(alignment: .leading, spacing: 6) {
                Text("Prompt").font(MSType.footnoteMedium).foregroundStyle(T3M.muted)
                TextField("What should the agent do each time?", text: $prompt, axis: .vertical)
                    .lineLimit(4...12).accessibilityLabel("Prompt")
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private var contextSection: some View {
        let projects = store.shell?.projects ?? []
        let projectValue: String = projects.first { $0.id == projectId }?.name ?? (projects.isEmpty ? "No projects available" : "Choose project")
        let projectOptions: [(String, String)] = projects.map { ($0.id, $0.name) }
        let modelValue: String = store.providers.first { $0.instanceId == providerId }?.label ?? (store.providers.isEmpty ? "No models available" : "Choose model")
        let modelOptions: [(String, String)] = store.providers.map { ($0.instanceId, $0.label) }
        return MSSection("Context") {
            msSelect("Project", value: projectValue, options: projectOptions, selected: projectId) { projectId = $0; o.threadId = nil }
            if !toBot {
                MSSeparator()
                msSelect("Model", value: modelValue, options: modelOptions, selected: providerId) { providerId = $0 }
            }
        }
    }

    /// Destination « A bot » : chaque exécution va dans la boîte de réception du bot, sans thread.
    private var toBot: Bool { o.destination?.isBot == true }

    private var destinationSection: some View {
        let choice: String = toBot ? ScheduleDestinationDTO.botKind : o.threadMode
        let modeValue: String = MSTaskText.destinations.first { $0.0 == choice }?.1 ?? ""
        let botId: String = o.destination?.botId ?? ""
        let botValue: String = bots?.first { $0.0 == botId }?.1
            ?? (botsFailed ? "Could not load bots" : bots == nil ? "Loading bots…" : bots?.isEmpty == true ? "No bots yet" : "Choose bot")
        let botFooter: String = "Each run goes to the bot's inbox. The bot works on it in its own thread."
            + (o.mode == "webhook" ? " Requests to this URL become tasks for the bot. Each action needs your approval." : "")
        return MSSection("Destination", footer: toBot ? botFooter : destinationFooter) {
            msSelect("Runs go to", value: modeValue, options: MSTaskText.destinations, selected: choice) { v in
                if v == ScheduleDestinationDTO.botKind {
                    o.destination = .bot(o.destination?.botId ?? bots?.first?.0)
                } else {
                    o.destination = nil
                    o.threadMode = v
                    if v == "new_thread" { o.threadId = nil }
                }
            }
            if toBot {
                MSSeparator()
                msSelect("Bot", value: botValue, options: bots ?? [], selected: botId) { o.destination = .bot($0) }
            } else if o.threadMode != "new_thread" {
                MSSeparator()
                MSActionRow(label: "Thread", value: threadLabel, disabled: projectId.isEmpty || saving) { pickingThread = true }
            }
        }
    }

    private var checkoutPathBinding: Binding<String> {
        Binding(get: { o.checkoutPath ?? "" }, set: { o.checkoutPath = $0 })
    }

    private var workspaceSection: some View {
        let projects = store.shell?.projects ?? []
        let names: [String: String] = ["worktree": "New worktree", "root": "Project checkout", "existing_worktree": "Specific checkout"]
        let options: [(String, String)] = [("worktree", "New worktree"), ("root", "Project checkout"), ("existing_worktree", "Specific checkout")]
        let branchValue: String = o.baseBranch ?? projects.first { $0.id == projectId }?.defaultBranch ?? "Default branch"
        return MSSection("Workspace") {
            msSelect("Run in", value: names[o.workspace] ?? "", options: options, selected: o.workspace) { o.workspace = $0 }
            if o.workspace == "worktree" {
                MSSeparator()
                // [ios-screens] T3 SettingsScheduledTaskBranch : écran de choix (MobileScreensTaskBranchPicker.swift).
                MSActionRow(label: "Base branch", value: branchValue,
                            disabled: projectId.isEmpty || saving) { pickingBranch = true }
            }
            if o.workspace == "existing_worktree" {
                MSSeparator()
                msField("Checkout path", text: checkoutPathBinding, placeholder: "/path/to/checkout")
            }
        }
    }

    private var saveButton: some View {
        let label: String = saving ? "Saving…" : task == nil ? "Create task" : "Save changes"
        let inactive: Bool = saving || !store.isConnected || taskMissing || (o.mode == "webhook" && enabled && webhookDenial != nil)
        return Button(action: save) {
            Text(label)
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(T3M.primary, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(inactive)
        .opacity(inactive ? 0.5 : 1)
    }

    private func chrome<V: View>(_ content: V) -> some View {
        let navTitle: String = task == nil ? "New scheduled task" : "Edit scheduled task"
        return content
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(hasChanges || saving)
            .toolbar {
                if hasChanges || saving {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { leave() } label: { Image(systemName: "chevron.left") }.accessibilityLabel("Back")
                    }
                }
            }
    }

    private var alertShown: Binding<Bool> {
        Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })
    }

    private func alerts<V: View>(_ content: V) -> some View {
        let alertTitle: String = alert?.0 ?? ""
        let alertMessage: String = alert?.1 ?? ""
        let project: Project? = store.shell?.projects.first { $0.id == projectId }
        return content
            .alert("Discard changes?", isPresented: $confirmDiscard) {
                Button("Keep editing", role: .cancel) {}
                Button("Discard changes", role: .destructive) { dismiss() }
            } message: { Text("Your unsaved changes will be lost.") }
            .alert(alertTitle, isPresented: alertShown) {
                Button("OK", role: .cancel) {}
            } message: { Text(alertMessage) }
            .alert("Rotate URL?", isPresented: $confirmRotate) {
                Button("Cancel", role: .cancel) {}
                Button("Rotate", role: .destructive) { rotate() }
            } message: { Text("The current URL stops working immediately.") }
            .navigationDestination(isPresented: $pickingBranch) { // [ios-screens]
                MobileScreensTaskBranchPicker(store: store, project: project, selected: o.baseBranch) { o.baseBranch = $0 }
                    .modifier(MobileHidesDock())
            }
            .navigationDestination(isPresented: $pickingThread) {
                MobileSettingsTaskThreadPicker(store: store, projectId: projectId, selected: o.threadId) { o.threadId = $0 }
                    .modifier(MobileHidesDock())
            }
            .task { await loadDraft() }
            .task { await loadBots() }
            .task { await watchTask() }
            .task { await MSManagedPolicy.shared.load(store) }
    }

    private var destinationFooter: String {
        switch o.threadMode {
        case "new_thread": return "Each run starts a new thread."
        case "continue": return o.threadId == nil ? "Runs continue one conversation. The first run starts the thread. Deleting it also deletes this task." : "Runs continue one conversation. Deleting it also deletes this task."
        default: return o.threadId == nil ? "Runs share one thread, each in a fresh session without earlier runs' context. The first run starts the thread. Deleting it also deletes this task." : "Runs share one thread, each in a fresh session without earlier runs' context. Deleting it also deletes this task."
        }
    }

    @ViewBuilder private var scheduleRows: some View {
        Picker("Schedule", selection: Binding(get: { o.mode }, set: { m in
            timeOpen = false; runAtOpen = nil
            if m == "webhook" && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                prompt = "A webhook request arrived:\n\n{{request}}\n\nDecide what it needs and act on it."
            }
            if m == "once" && o.runAtMs == nil {
                let next = Calendar.current.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? Date()
                o.runAtMs = Int64(next.timeIntervalSince1970 * 1000)
            }
            o.mode = m
        })) {
            Text("At a time").tag("fixed_time")
            Text("Once").tag("once")
            Text("Interval").tag("interval")
            if webhookDenial == nil || savedMode == "webhook" || o.mode == "webhook" { Text("On webhook").tag("webhook") }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16).padding(.vertical, 12)
        switch o.mode {
        case "fixed_time":
            MSSeparator()
            timeRow(label: "Time", value: MSTaskText.time(o.timeOfDay), a11y: "Time, \(MSTaskText.time(o.timeOfDay)) \(TimeZone.current.abbreviation() ?? "")") { timeOpen.toggle() }
            if timeOpen {
                DatePicker("Time", selection: Binding(get: { timeDate }, set: { d in
                    let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                    o.timeOfDay = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
                }), displayedComponents: .hourAndMinute)
                .datePickerStyle(.wheel).labelsHidden().frame(maxWidth: .infinity)
            }
            MSSeparator()
            Menu {
                Button { o.weekdays = [0, 1, 2, 3, 4, 5, 6] } label: { checkLabel("Every day", Set(o.weekdays).count == 7) }
                Button { o.weekdays = [1, 2, 3, 4, 5] } label: { checkLabel("Weekdays", Set(o.weekdays) == [1, 2, 3, 4, 5]) }
                Divider()
                ForEach(MSTaskText.days, id: \.self) { d in
                    Button {
                        if o.weekdays.contains(d) { o.weekdays.removeAll { $0 == d } } else { o.weekdays.append(d) }
                    } label: { checkLabel(MSTaskText.dayLabel(d), o.weekdays.contains(d)) }
                    .menuActionDismissBehavior(.disabled)
                }
            } label: { selectLabel("Repeat", MSTaskText.repeatLabel(o.weekdays)) }
            .accessibilityLabel("Repeat, \(MSTaskText.repeatLabel(o.weekdays))")
        case "once":
            let at = Date(timeIntervalSince1970: Double(o.runAtMs ?? 0) / 1000)
            ForEach(["date", "time"], id: \.self) { field in
                MSSeparator()
                let v = field == "date" ? at.formatted(date: .abbreviated, time: .omitted) : at.formatted(date: .omitted, time: .shortened)
                timeRow(label: field == "date" ? "Date" : "Time", value: v, a11y: field == "date" ? "Date, \(v)" : "Time, \(v)") { runAtOpen = runAtOpen == field ? nil : field }
                if runAtOpen == field {
                    DatePicker(field == "date" ? "Date" : "Time", selection: Binding(get: { at }, set: { o.runAtMs = Int64($0.timeIntervalSince1970 * 1000) }),
                               displayedComponents: field == "date" ? .date : .hourAndMinute)
                    .datePickerStyle(.wheel).labelsHidden().frame(maxWidth: .infinity)
                }
            }
        case "webhook":
            if let denial = webhookDenial, enabled {
                MSSeparator()
                Text("\(denial) Switch the task to a timer, or turn it off, to save it.")
                    .font(MSType.footnote).foregroundStyle(T3M.muted).padding(.horizontal, 16).padding(.vertical, 12)
            } else {
                webhookRows
            }
        default:
            MSSeparator()
            msField("Minutes between runs", text: $intervalMinutes, placeholder: "60", keyboard: .decimalPad)
            if !((Double(intervalMinutes) ?? 0) >= 1) {
                Text("Intervals must be at least 1 minute. Update this interval before saving.")
                    .font(MSType.footnote).foregroundStyle(T3M.danger).padding(.horizontal, 16).padding(.bottom, 12)
            } else if let t = task, t.cronExpr != "webhook", savedMode == nil || savedMode == "interval", (1..<60).contains(t.intervalSecs) {
                Text("This task previously ran more than once per minute. Saving requires an interval of at least 1 minute.")
                    .font(MSType.footnote).foregroundStyle(T3M.muted).padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        if o.mode != "webhook" {
            MSSeparator()
            msField("Gate script (optional)", text: $o.gateScript, placeholder: "test -n \"$(git status --porcelain)\"", mono: true)
        }
        MSSeparator()
        HStack {
            Text("Enabled").font(MSType.body)
            Spacer()
            Toggle("Task enabled", isOn: $enabled).labelsHidden().tint(T3M.primary).accessibilityLabel("Task enabled")
        }
        .padding(.horizontal, MSMetrics.hig.hPad).frame(minHeight: MSMetrics.hig.minRow)
    }

    /// Explications des champs de l'horaire, derrière le bouton (i) de la section.
    static let scheduleInfo = "Gate script: runs before each scheduled run. The agent starts only if it exits 0."
    static let webhookInfo = """
        The prompt can use {{body.a.b}}, {{headers.name}}, {{query.name}}, {{body}} and {{request}}. The filled-in prompt is all the agent sees.

        Filters: runs only when every filter matches. Other requests are logged as filtered. Separate “is one of” values with commas; a value can't contain a comma.

        Requests with the same duplicate key run only once within 7 days. Coalescing runs the latest payload when the window from the first delivery closes. Empty keys run normally.
        """

    @ViewBuilder private var webhookRows: some View {
        MSSeparator()
        VStack(alignment: .leading, spacing: 8) {
            if let t = liveTask {
                // T3 webhookAddress : par le tunnel Fondation Connect (127.0.0.1), l'adresse locale ne sert pas
                // à un appelant externe ; seul le chemin est montré, sans copie.
                let copyable = store.baseURL.host != "127.0.0.1"
                let url = copyable ? store.baseURL.appendingPathComponent("api/hooks/\(t.webhookToken)").absoluteString : "/api/hooks/\(t.webhookToken)"
                Button {
                    UIPasteboard.general.string = url
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(copied ? "Copied" : copyable ? "Webhook URL" : "Webhook path").font(MSType.body).foregroundStyle(T3M.fg)
                        Text(url).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(2).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .disabled(!copyable)
                .accessibilityLabel("Copy webhook URL")
                .accessibilityHint("Copies the URL to the clipboard")
                Button(rotating ? "Rotating…" : "Rotate URL", role: .destructive) { confirmRotate = true }
                    .disabled(rotating || saving)
                    .font(.system(size: 16, weight: .medium))
                    .frame(minHeight: 40)
            } else {
                Text("Save the task to get its webhook URL.").font(MSType.footnote).foregroundStyle(T3M.muted)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        MSSeparator()
        msField("Skip requests older than (minutes)", text: $maxAgeText, placeholder: "Run every request", keyboard: .numberPad)
        ForEach(Array(o.filters.enumerated()), id: \.element.id) { i, f in
            MSSeparator()
            HStack {
                Text("Filter \(i + 1)").font(MSType.footnote).foregroundStyle(T3M.muted)
                Spacer()
                Button { o.filters.removeAll { $0.id == f.id } } label: { Image(systemName: "trash").foregroundStyle(T3M.danger) }
                    .buttonStyle(.plain).accessibilityLabel("Remove filter \(i + 1)")
            }
            .padding(.horizontal, 16).padding(.top, 12)
            msField("Path", text: filterBinding(f.id, \.path), placeholder: "body.action", mono: true)
            msSelect("Test", value: MSTaskText.filterOps.first { $0.0 == f.op }?.1 ?? "", options: MSTaskText.filterOps, selected: f.op) { v in
                if let k = o.filters.firstIndex(where: { $0.id == f.id }) { o.filters[k].op = v }
            }
            if f.op != "exists" {
                msField(f.op == "in" ? "Values, comma-separated" : "Value", text: filterBinding(f.id, \.value), placeholder: f.op == "in" ? "opened, reopened" : "opened")
            }
        }
        if o.filters.count < 8 {
            MSSeparator()
            Button { o.filters.append(.init()) } label: {
                HStack { Text("Add filter").font(MSType.body).foregroundStyle(T3M.fg); Spacer(); Image(systemName: "plus").foregroundStyle(T3M.fg) }
                    .padding(.horizontal, MSMetrics.hig.hPad).frame(minHeight: MSMetrics.hig.minRow).contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
        }
        MSSeparator()
        msField("Duplicate request key", text: $o.replayKey, placeholder: "{{headers.delivery-id}}", mono: true)
        MSSeparator()
        msField("Coalesce key template", text: $o.coalesceKey, placeholder: "{{body.id}}", mono: true)
        MSSeparator()
        msField("Coalesce window (seconds, 10–3600)", text: Binding(get: { o.coalesceWindowSecs.map(String.init) ?? "" }, set: { o.coalesceWindowSecs = Int($0) }),
                placeholder: "120", keyboard: .numberPad)
        if o.signature != nil {
            MSSeparator()
            Text("Signature check configured on desktop/web.")
                .font(MSType.footnote).foregroundStyle(T3M.muted).padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private var timeDate: Date {
        let p = o.timeOfDay.split(separator: ":").compactMap { Int($0) }
        return Calendar.current.date(bySettingHour: p.first ?? 9, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
    }

    private func filterBinding(_ id: String, _ kp: WritableKeyPath<MSTaskOptions.Filter, String>) -> Binding<String> {
        Binding(get: { o.filters.first { $0.id == id }?[keyPath: kp] ?? "" },
                set: { v in if let k = o.filters.firstIndex(where: { $0.id == id }) { o.filters[k][keyPath: kp] = v } })
    }

    private func msField(_ label: String, text: Binding<String>, placeholder: String, keyboard: UIKeyboardType = .default, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(MSType.footnoteMedium).foregroundStyle(T3M.muted)
            TextField(placeholder, text: text)
                .font(mono ? .system(size: 15, design: .monospaced) : MSType.body)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never).autocorrectionDisabled(mono)
                .disabled(saving)
                .accessibilityLabel(label)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func msSelect(_ label: String, value: String, options: [(String, String)], selected: String, onSelect: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(options, id: \.0) { opt in
                Button { onSelect(opt.0) } label: { checkLabel(opt.1, opt.0 == selected) }
            }
        } label: { selectLabel(label, value) }
        .disabled(saving)
        .accessibilityLabel("\(label), \(value)")
    }

    private func selectLabel(_ label: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(label).font(MSType.body).foregroundStyle(T3M.fg)
            Spacer(minLength: 8)
            Text(value).font(MSType.footnote).foregroundStyle(T3M.muted).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.chevron)
        }
        .padding(.horizontal, MSMetrics.hig.hPad).frame(minHeight: MSMetrics.hig.minRow).contentShape(Rectangle())
    }

    @ViewBuilder private func checkLabel(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func timeRow(label: String, value: String, a11y: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(label).font(MSType.body).foregroundStyle(T3M.fg)
                Spacer()
                Text(value).font(MSType.footnote).foregroundStyle(T3M.muted)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.chevron)
            }
            .padding(.horizontal, MSMetrics.hig.hPad).frame(minHeight: MSMetrics.hig.minRow).contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityLabel(a11y)
    }

    private func leave() {
        if saving { alert = ("Saving task", "Wait for the task to finish saving before leaving."); return }
        confirmDiscard = true
    }

    private func loadDraft() async {
        guard !loaded else { return }
        loaded = true
        if let t = task {
            title = t.title; prompt = t.prompt; projectId = t.projectId; providerId = t.providerInstanceId; enabled = t.enabled
            intervalMinutes = t.intervalSecs <= 0 ? "60"
                : t.intervalSecs % 60 == 0 ? String(t.intervalSecs / 60)
                : String(format: "%g", Double(t.intervalSecs) / 60)
            if let saved = await MSTaskOptions.load(store, t.id) { o = saved; savedMode = saved.mode } else {
                o.mode = t.cronExpr == "webhook" ? "webhook" : "interval"
                o.workspace = "root"
            }
        } else {
            projectId = MSFilter.shared.projectId ?? store.shell?.projects.first?.id ?? ""
            providerId = store.settings?.defaultProviderInstanceId ?? store.providers.first?.instanceId ?? ""
        }
        maxAgeText = o.maxDeliveryAgeMinutes.map(String.init) ?? ""
        baseline = snapshot
    }

    /// Relancée à chaque retour sur l'éditeur : garde une liste déjà lue, réessaie après un échec,
    /// et ignore une requête annulée (navigation) au lieu de la compter comme un échec.
    private func loadBots() async {
        if bots != nil && !botsFailed { return }
        bots = nil
        botsFailed = false
        let list = await fetchBots()
        guard !Task.isCancelled else { return }
        bots = list ?? []
        botsFailed = list == nil
    }

    /// Bots de l'environnement (id, nom) lus sur /api/bots, à part du brouillon. nil : échec.
    private func fetchBots() async -> [(String, String)]? {
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/bots"))
        req.timeoutInterval = 10
        guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return nil }
        return list.compactMap { b in (b["id"] as? String).map { ($0, (b["name"] as? String) ?? $0) } }
    }

    /// T3 : la liste des tâches reste suivie pendant l'édition ; une tâche supprimée ailleurs ne peut plus être enregistrée.
    private func watchTask() async {
        guard let id = task?.id else { return }
        while !Task.isCancelled {
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/schedules"))
            req.timeoutInterval = 5
            if let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
               let list = try? JSONDecoder().decode([ScheduledTask].self, from: d) {
                taskMissing = !list.contains { $0.id == id }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func save() {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines), text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let minutes = Double(intervalMinutes) ?? 0
        if o.mode == "interval" && minutes < 1 { alert = ("Invalid interval", "Intervals must be at least 1 minute."); return }
        if saving || taskMissing || environmentUnavailable { return }
        if o.mode == "webhook" {
            let raw = maxAgeText.trimmingCharacters(in: .whitespaces)
            if raw.isEmpty { o.maxDeliveryAgeMinutes = nil }
            else if let m = Int(raw), (1...Self.maxDeliveryAgeMinutes).contains(m) { o.maxDeliveryAgeMinutes = m }
            else { alert = ("Invalid age limit", "Enter whole minutes from 1 to \(Self.maxDeliveryAgeMinutes), or leave it blank."); return }
        }
        if o.mode == "once" && !offersOnce {
            alert = ("Once is not available here", "This environment runs an older Fondation. Update it to schedule a one-time task, or pick another schedule."); return
        }
        if o.mode == "webhook" && enabled && webhookDenial != nil { return }
        if o.mode == "webhook" {
            if o.filters.contains(where: { $0.path.trimmingCharacters(in: .whitespaces).isEmpty || ($0.op != "exists" && $0.value.trimmingCharacters(in: .whitespaces).isEmpty) }) {
                alert = ("Invalid filter", "Each filter needs a path and, except for exists, a value."); return
            }
            if let w = o.coalesceWindowSecs, !(10...3600).contains(w) {
                alert = ("Invalid webhook settings", "Each dedupe key must contain a valid request placeholder. The coalesce window must be whole seconds from 10 to 3600, or blank."); return
            }
            for k in [o.replayKey, o.coalesceKey] where !k.isEmpty && !k.contains("{{") {
                alert = ("Invalid webhook settings", "Each dedupe key must contain a valid request placeholder. The coalesce window must be whole seconds from 10 to 3600, or blank."); return
            }
        }
        if o.mode == "fixed_time" && o.weekdays.isEmpty { alert = ("Incomplete task", "Add a name, prompt, project, model, valid schedule, and checkout path if needed."); return }
        guard !name.isEmpty, !text.isEmpty, !projectId.isEmpty, toBot || !providerId.isEmpty,
              toBot || o.workspace != "existing_worktree" || !(o.checkoutPath ?? "").trimmingCharacters(in: .whitespaces).isEmpty else {
            alert = ("Incomplete task", "Add a name, prompt, project, model, valid schedule, and checkout path if needed."); return
        }
        if toBot && (o.destination?.botId ?? "").isEmpty {
            alert = ("Choose a bot", "Pick the bot that receives each run."); return
        }
        if store.shell?.projects.contains(where: { $0.id == projectId }) != true {
            alert = ("Project unavailable", "Choose a project in this environment."); return
        }
        saving = true
        let id = task?.id ?? "sch_\(UUID().uuidString.prefix(8).lowercased())"
        var json: [String: Any] = [
            "id": id, "project_id": projectId, "title": name, "prompt": text, "provider_instance_id": providerId,
            "runtime_mode": task?.runtimeMode ?? "auto",
            "interval_secs": o.mode == "interval" ? Int(minutes * 60) : 0,
            "enabled": enabled,
            "webhook_token": task?.webhookToken ?? "whk_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased())",
            "run_count": task?.runCount ?? 0,
        ]
        json["cron_expr"] = o.mode == "webhook" ? "webhook" : NSNull()
        if let l = task?.lastRunAtMs { json["last_run_at_ms"] = l }
        if let l = task?.lastThreadId { json["last_thread_id"] = l }
        let opts = o
        Task {
            if let data = try? JSONSerialization.data(withJSONObject: json), let t = try? JSONDecoder().decode(ScheduledTask.self, from: data) {
                _ = await store.putKV(MSTaskOptions.key(id), json: (try? JSONEncoder().encode(opts)) ?? Data())
                await store.upsertSchedule(t)
                saving = false
                baseline = snapshot
                dismiss()
            } else {
                saving = false
                alert = ("Could not save task", "The task could not be saved.")
            }
        }
    }

    private func rotate() {
        guard let t = liveTask else { return }
        rotating = true
        Task {
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/schedules/\(t.id)/rotate-webhook"))
            req.httpMethod = "POST"
            let ok = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
            await store.refreshAdminData()
            rotating = false
            if !ok { alert = ("Could not rotate URL", "The environment did not answer.") }
        }
    }
}

/// « Thread » (ScheduledTaskPickerScreens.tsx) : fils du projet, recherche en bas.
struct MobileSettingsTaskThreadPicker: View {
    @Bindable var store: FondationStoreViewModel
    /// nil : aucun formulaire de tâche ouvert (MissingTaskDraft de T3), atteint par le lien Debug
    /// fondation://debug/scheduled-task-picker (MobileSettingsTestHooks.swift).
    let projectId: String?
    let selected: String?
    let onPick: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        if projectId == nil {
            MSPage { MSNote("Open a scheduled task form first.") }
                .navigationTitle("Scheduled task")
                .navigationBarTitleDisplayMode(.inline)
        } else {
            picker
        }
    }

    private var picker: some View {
        let projectExists = store.shell?.projects.contains { $0.id == projectId } ?? false
        let threads = (store.shell?.activeThreads ?? []).filter { $0.projectId == projectId }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
        return MSPage {
            if !projectExists {
                MSNote("This project is no longer available.")
            } else {
                MSSection {
                    MSChoice(label: "First run starts it", selected: selected == nil) { onPick(nil); dismiss() }
                    ForEach(threads) { t in
                        MSChoice(label: t.title.isEmpty ? "Untitled thread" : t.title, description: t.branch, selected: selected == t.id, separated: true) { onPick(t.id); dismiss() }
                    }
                }
                if threads.isEmpty && !query.isEmpty { MSNote("No matching threads") }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(T3M.muted)
                TextField("Search threads", text: $query).accessibilityLabel("Search threads")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(T3M.muted) }
                        .accessibilityLabel("Clear thread search")
                }
            }
            .padding(.horizontal, 16).frame(height: 48)
            .mobileGlassCapsule()
            .padding(.horizontal, 20).padding(.bottom, 8)
        }
        .navigationTitle("Scheduled task")
        .navigationBarTitleDisplayMode(.inline)
    }
}
