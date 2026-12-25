import SwiftUI
import UIKit
import FondationKit

// [ios-misc] Workflows iOS, copie mobile features/workflows et client-runtime/workflows.ts :
// - WorkflowsScreen.tsx : onglets Needs you / Running / All, puces All kinds / <kind> N, lignes de run
//   (pastille du workflow, mot d'état workflowRunState, ligne workflowRunNow, temps relatif),
//   Hide skipped / Show N skipped, états vides.
// - WorkflowRunRouteScreen.tsx : cartes de question sous l'étape qui demande (Needs you, asked ...,
//   corps, choix et leur description, raison exigée "<choix> needs a reason.", Ask the agent first),
//   carte Paused + Resume now, Cancel run (Cancel this run? / Keep it / Cancel run), erreurs, run absent.
// - WorkflowTimeline.tsx : fil des étapes (étapes rapides repliées "a · b and N more", groupe
//   "N in parallel" / "N running" avec branches, verbes working / sleeping / waiting / queued /
//   under way, apartés You answered / <qui> answered / nobody answered / withdrawn by <qui>, failed).
// - WorkflowStepSheet.tsx + WorkflowStepCard.tsx : feuille d'une étape (Loading the step…, Working /
//   Done / Failed, Answered <choix>: <raison>, by you, Withdrawn by <qui>, Watch live / Transcript,
//   Open run).
// - WorkflowRunsAbout.tsx : section "Workflow runs" d'une issue (runs dont elle est le sujet).
// Moteur : crates/fondation-remote/src/workflows_labs.rs (étapes parallèles, file, retrait, agents).

struct MobileWfChoice: Decodable, Hashable { let value: String; let description: String?; let needs_reason: Bool }
struct MobileWfQuestion: Decodable, Hashable {
    let step: Int; let beat: String?; let title: String; let body: String?; let kind: String; let choices: [String]
    let choice_info: [MobileWfChoice]?; let asked_ms: Int64?
    let answer: String?; let reason: String?; let answered_by: String?; let answered_session: String?; let answered_ms: Int64?
    let withdrawn_by: String?; let withdrawn_reason: String?; let skipped: Bool; let thread_id: String?

    var isOpen: Bool { answer == nil && !skipped && withdrawn_by == nil }
    var options: [MobileWfChoice] {
        choice_info ?? choices.map { MobileWfChoice(value: $0, description: nil, needs_reason: false) }
    }
}
struct MobileWfEvent: Decodable, Hashable { let at_ms: Int64; let text: String }
struct MobileWfBeat: Decodable, Hashable {
    let name: String; let kind: String; let status: String; let start_ms: Int64; let end_ms: Int64
    let step: Int; let parallel: Bool; let ahead: Int?; let detail: String?; let said: String?
    let thread_id: String?; let provider: String?; let child_run: String?; let child_title: String?

    var running: Bool { status == "running" || status == "queued" }
}
struct MobileWfSubject: Codable, Hashable { let kind: String; let number: Int; let title: String? }
struct MobileWfRun: Decodable, Hashable, Identifiable {
    let id: String; let workflow: String; let file: String; let status: String; let step: Int
    let started_ms: Int64; let updated_ms: Int64; let transcript: [MobileWfEvent]; let questions: [MobileWfQuestion]
    let beats: [MobileWfBeat]?; let detail: String?; let unregistered: Bool?; let parent_run: String?
    let subject: MobileWfSubject?
    /// `pauses` / `resumesAt` : pauses d'affilée, et quand le run reprend tout seul (nil : il attend).
    let pauses: Int?; let resumes_at_ms: Int64?

    var steps: [MobileWfBeat] { beats ?? [] }
    var openQuestions: [MobileWfQuestion] {
        ["waiting", "running"].contains(status) ? questions.filter { $0.step == step && $0.isOpen } : []
    }
    var openQuestion: MobileWfQuestion? { openQuestions.first }
    /// "skipped" : runs sautés. Ici : run fini dont chaque question a été sautée.
    var isSkipped: Bool { !questions.isEmpty && questions.allSatisfy(\.skipped) && status == "completed" }
    var tab: String {
        if !openQuestions.isEmpty { return "needs-you" }
        switch status {
        case "waiting", "stopped", "failed": return "needs-you"
        case "running": return "running"
        default: return "all"
        }
    }
    /// workflowRunState : mot + ton.
    func state(_ all: [MobileWfRun] = []) -> (word: String, color: Color) {
        if !openQuestions.isEmpty { return ("Needs you", MStyle.warning) }
        switch status {
        case "failed": return ("Paused", MStyle.danger)
        case "running", "waiting":
            if children(all).contains(where: { !$0.openQuestions.isEmpty }) { return ("Needs you", MStyle.warning) }
            let live = steps.filter { $0.step == step }
            if live.contains(where: { $0.status == "running" && ["agent", "step", "run"].contains($0.kind) }) { return ("Working", MStyle.primary) }
            if live.contains(where: { $0.status == "running" && $0.kind == "sleep" }) { return ("Sleeping", MStyle.muted) }
            if live.contains(where: { $0.status == "queued" }) { return ("Queued", MStyle.muted) }
            return ("Working", MStyle.primary)
        case "stopped": return ("Stopped", MStyle.muted)
        case "cancelled": return ("Cancelled", MStyle.muted)
        default: return ("Done", MStyle.muted)
        }
    }
    func children(_ all: [MobileWfRun]) -> [MobileWfRun] { all.filter { $0.parent_run == id } }
    /// workflowRunNow : ce que le run fait maintenant.
    func now(_ all: [MobileWfRun] = []) -> String {
        let asked = openQuestions
        if let q = asked.first {
            return asked.count > 1 ? "Asks: \(q.title) and \(asked.count - 1) more" : "Asks: \(q.title)"
        }
        let line = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").first ?? s }
        switch status {
        case "failed": return detail.map(line) ?? "A step failed"
        case "running", "waiting":
            if let holding = children(all).first(where: { !$0.openQuestions.isEmpty || $0.status == "failed" }) {
                return "\(holding.workflow): \(holding.now(all))"
            }
            let live = steps.filter { $0.step == step && $0.status == "running" }
            if let a = live.first(where: { $0.kind == "agent" }) { return "\(a.name) is working" }
            if let s = live.first(where: { $0.kind == "sleep" }) { return "Sleeping at \(s.name)" }
            if let q = steps.first(where: { $0.step == step && $0.status == "queued" }), live.isEmpty { return "Queued for \(q.name)" }
            let open = children(all).filter { !["completed", "cancelled", "failed"].contains($0.status) }
            if open.count == 1 { return "Runs \(open[0].workflow)" }
            if open.count > 1 { return "\(open.count) runs under way" }
            return "Running its own steps"
        case "completed":
            return steps.last(where: { $0.said != nil })?.said.map(line) ?? "Finished"
        default:
            return detail.map(line) ?? "Ended early"
        }
    }
}

/// Session de ce client sur le serveur : "You answered" se décide par session, jamais par nom.
enum MobileWorkflowSession {
    static var id: String {
        let k = "fondation.workflows.session"
        if let v = UserDefaults.standard.string(forKey: k) { return v }
        let v = UUID().uuidString
        UserDefaults.standard.set(v, forKey: k)
        return v
    }
    static var clientName: String { "Fondation on \(UIDevice.current.model)" }
}

@MainActor
struct MobileWorkflowsClient {
    let base: URL
    func req(_ path: String, _ method: String = "GET", _ body: [String: Any]? = nil, query: [URLQueryItem] = []) async -> (Data, Int)? {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query }
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        if let body {
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        guard let (d, resp) = try? await DaemonClient.shared.data(for: r) else { return nil }
        return (d, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }
    func runs(subject: String? = nil) async -> [MobileWfRun]? {
        guard let (d, c) = await req("api/labs/workflows/runs", query: subject.map { [URLQueryItem(name: "subject", value: $0)] } ?? []),
              c == 200 else { return nil }
        return try? JSONDecoder().decode([MobileWfRun].self, from: d)
    }
    /// nil si l'action a réussi, sinon le message du serveur.
    func act(_ id: String, _ action: String, choice: String? = nil, reason: String? = nil, step: String? = nil) async -> String? {
        var b: [String: Any] = ["by": MobileWorkflowSession.clientName, "session": MobileWorkflowSession.id]
        if let choice { b["choice"] = choice }
        if let step { b["step"] = step }
        if let reason, !reason.trimmingCharacters(in: .whitespaces).isEmpty { b["reason"] = reason }
        guard let (d, c) = await req("api/labs/workflows/runs/\(id)/\(action)", "POST", b) else { return "Could not reach the server" }
        return c == 200 ? nil : (String(data: d, encoding: .utf8) ?? "Request failed")
    }
}

/// WorkflowChip : deux lettres, même couleur à chaque fois pour un workflow.
struct MobileWorkflowChip: View {
    let name: String
    private static let tones: [(Color, Color)] = [
        (MStyle.primary.opacity(0.15), MStyle.primary), (MStyle.warning.opacity(0.2), MStyle.warning),
        (MStyle.danger.opacity(0.15), MStyle.danger), (MStyle.overlay.opacity(0.1), MStyle.muted), (MStyle.overlay.opacity(0.1), MStyle.fg),
    ]
    var body: some View {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.count > 1 ? String(words[0].prefix(1) + words[1].prefix(1)) : String(name.prefix(2))
        let tone = Self.tones[abs(name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % Self.tones.count]
        Text(letters.uppercased()).glyphFont(10, weight: .bold).foregroundStyle(tone.1)
            .frame(width: 24, height: 20).background(tone.0, in: RoundedRectangle(cornerRadius: 6))
    }
}

extension Notification.Name {
    /// Ouvre un fil d'agent depuis un run (ferme la feuille Workflows d'abord).
    static let mobileWorkflowOpenThread = Notification.Name("fondation.mobile.workflowOpenThread")
}

struct MobileWorkflowsScreen: View {
    @Bindable var store: FondationStoreViewModel
    @State private var runs: [MobileWfRun] = []
    @State private var loaded = false
    @State private var failed = false
    @State private var tab: String?
    @State private var kind: String?
    @State private var showSkipped = false

    private var client: MobileWorkflowsClient { MobileWorkflowsClient(base: store.baseURL) }
    private static let order = ["needs-you", "running", "all"]
    private static let nothing = ["needs-you": "Nothing waits on you.", "running": "Nothing is running.", "all": "No runs yet."]

    /// Les runs enfants se lisent sous leur parent.
    private var roots: [MobileWfRun] { runs.filter { $0.parent_run == nil } }
    private var shown: String {
        tab ?? Self.order.first { t in roots.contains { $0.tab == t && t != "all" } } ?? "all"
    }
    private var visible: [MobileWfRun] { showSkipped ? roots : roots.filter { !$0.isSkipped } }
    private var inTab: [MobileWfRun] {
        let base = shown == "all" ? visible : visible.filter { $0.tab == shown }
        return base.sorted { $0.updated_ms > $1.updated_ms }
    }
    private var kinds: [(String, Int)] {
        guard shown == "needs-you" else { return [] }
        var counts: [String: Int] = [:]
        for r in roots where r.tab == "needs-you" { for q in r.openQuestions { counts[q.kind, default: 0] += 1 } }
        return counts.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    private var listed: [MobileWfRun] {
        guard shown == "needs-you", let kind else { return inTab }
        return inTab.filter { $0.openQuestions.contains { $0.kind == kind } }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if MobileReconnectRules.replacesPage(connected: store.isConnected, loaded: !runs.isEmpty) {
                    empty("No environment connected", "Connect an environment to see its workflow runs.")
                } else if failed && runs.isEmpty {
                    VStack(spacing: 12) {
                        empty("Couldn't load workflow runs", "Check that your Mac is awake and Fondation is open, then try again.",
                              symbol: "exclamationmark.triangle")
                        Button("Try again") { Task { await reload() } }.buttonStyle(.bordered)
                    }
                } else if runs.isEmpty {
                    if loaded {
                        empty("No workflow runs yet", "Write one on your computer, under Workflows, then Definitions.")
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
                    }
                } else {
                    Picker("Workflow runs", selection: Binding(get: { shown }, set: { tab = $0 })) {
                        Text("Needs you").tag("needs-you")
                        Text("Running").tag("running")
                        Text("All").tag("all")
                    }
                    .pickerStyle(.segmented).padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
                    if !kinds.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                chip("All kinds", selected: kind == nil) { tab = "needs-you"; kind = nil }
                                ForEach(kinds, id: \.0) { k in
                                    // Question sans type, « Other ».
                                    chip("\(k.0.isEmpty ? "Other" : k.0) \(k.1)", selected: kind == k.0) { tab = "needs-you"; kind = k.0 }
                                }
                            }
                            .padding(.horizontal, 20).padding(.bottom, 8)
                        }
                    }
                    if listed.isEmpty {
                        Text(kind != nil && shown == "needs-you" ? "No questions of this kind wait on you." : (Self.nothing[shown] ?? ""))
                            .textFont(14).foregroundStyle(MStyle.muted)
                            .frame(maxWidth: .infinity).padding(.vertical, 24)
                    } else {
                        ForEach(listed) { r in
                            NavigationLink(value: MobileWorkflowRoute(id: r.id)) { MobileWorkflowRunRow(run: r, all: runs) }
                                .buttonStyle(.plain)
                        }
                    }
                    let skipped = roots.filter(\.isSkipped).count
                    if shown == "all" && skipped > 0 {
                        Button { showSkipped.toggle() } label: {
                            Text(showSkipped ? "Hide skipped" : "Show \(skipped) skipped")
                                .textFont(12).foregroundStyle(MStyle.muted)
                                .frame(maxWidth: .infinity).padding(.vertical, 16)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.bottom, 96)
        }
        .mobileConnectionStatus(store, visible: !runs.isEmpty)
        .background(MStyle.screen)
        .pageInfoNote("", "A workflow ties agents, code, schedules and questions to you into one run that survives restarts. Write one on your computer, under Workflows, then Definitions.")
        .msPageInfo()
        .navigationTitle("Workflows")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: MobileWorkflowRoute.self) { r in
            MobileWorkflowRunScreen(store: store, runId: r.id)
        }
        .refreshable { await reload() }
        .task {
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func reload() async {
        if let r = await client.runs() { runs = r; failed = false } else { failed = true }
        loaded = true
    }

    private func empty(_ title: String, _ detail: String, symbol: String = "point.3.connected.trianglepath.dotted") -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).glyphFont(28).foregroundStyle(MStyle.muted).padding(.bottom, 6)
                .accessibilityHidden(true)
            Text(title).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
            Text(detail).textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.horizontal, 32).padding(.top, 120)
        .accessibilityElement(children: .combine)
    }

    private func chip(_ label: String, selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).textFont(13, weight: .medium)
                .foregroundStyle(selected ? MStyle.screen : MStyle.fg)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(selected ? MStyle.fg : MStyle.overlay.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct MobileWorkflowRoute: Hashable { let id: String }

/// RunRow.
struct MobileWorkflowRunRow: View {
    let run: MobileWfRun
    var all: [MobileWfRun] = []
    var body: some View {
        let st = run.state(all)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                MobileWorkflowChip(name: run.workflow)
                Text(run.file).textFont(12).foregroundStyle(MStyle.muted).lineLimit(1)
                Spacer(minLength: 4)
                Text(st.word).textFont(12, weight: .medium).foregroundStyle(st.color)
            }
            Text(run.workflow).textFont(16, weight: .medium).foregroundStyle(MStyle.fg).lineLimit(1)
            HStack(spacing: 8) {
                Text(run.now(all)).textFont(12).foregroundStyle(MStyle.muted).lineLimit(1)
                Spacer(minLength: 4)
                Text(FStyle.relative(run.updated_ms)).textFont(12).foregroundStyle(MStyle.muted)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) { Rectangle().fill(MStyle.borderSubtle).frame(height: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(run.workflow), \(st.word)")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Fil des étapes (WorkflowTimeline)

/// Une ligne du fil : étapes rapides repliées, un beat, ou un groupe parallèle.
enum MobileWfFeedRow: Identifiable {
    case quick([MobileWfBeat])
    case beat(MobileWfBeat)
    case together([MobileWfBeat])
    var id: String {
        switch self {
        case .quick(let b): return "q:" + (b.first.map { "\($0.step):\($0.name)" } ?? "")
        case .beat(let b): return "b:\(b.step):\(b.name)"
        case .together(let b): return "t:" + (b.first.map { "\($0.step)" } ?? "")
        }
    }
    /// buildWorkflowTimeline + buildWorkflowFeed : les notes finies entre deux beats se replient.
    static func feed(_ beats: [MobileWfBeat]) -> [MobileWfFeedRow] {
        var rows: [MobileWfFeedRow] = []
        var quick: [MobileWfBeat] = []
        func flush() { if !quick.isEmpty { rows.append(.quick(quick)); quick = [] } }
        var seen = Set<Int>()
        for b in beats {
            if b.parallel {
                guard !seen.contains(b.step) else { continue }
                seen.insert(b.step)
                flush()
                rows.append(.together(beats.filter { $0.step == b.step }))
            } else if b.kind == "note" && b.status == "done" {
                quick.append(b)
            } else {
                flush()
                rows.append(.beat(b))
            }
        }
        flush()
        return rows
    }
}

enum MobileWfTone {
    case input, failed, working, quiet, done
    var color: Color {
        switch self {
        case .input: return MStyle.warning
        case .failed: return MStyle.danger
        case .working: return MStyle.primary
        case .quiet: return MStyle.muted
        case .done: return MStyle.emerald
        }
    }
}

enum MobileWfText {
    static func oneLine(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").first(where: { !$0.isEmpty }) ?? s
    }
    /// workflowStepTime.
    static func duration(_ ms: Int64) -> String {
        let s = max(0, Int(ms / 1000))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return s % 60 == 0 ? "\(s / 60)m" : "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }
}

struct MobileWorkflowTimeline: View {
    let run: MobileWfRun
    let all: [MobileWfRun]
    let question: (MobileWfBeat) -> MobileWfQuestion?
    let renderQuestion: (MobileWfQuestion) -> AnyView
    let pause: AnyView?
    let onOpen: (MobileWfFeedRow) -> Void

    private func asks(_ b: MobileWfBeat) -> Bool { b.status == "running" && (b.kind == "ask" || question(b) != nil) }
    private func tone(_ b: MobileWfBeat) -> MobileWfTone {
        if b.status == "failed" { return .failed }
        if asks(b) { return .input }
        if b.running { return ["sleep", "wait"].contains(b.kind) || b.status == "queued" ? .quiet : .working }
        return .done
    }
    private func verb(_ b: MobileWfBeat) -> String? {
        guard b.running else { return nil }
        if asks(b) { return question(b) == nil ? nil : "Needs you" }
        if b.status == "queued" {
            let n = b.ahead ?? 0
            return n == 0 ? "queued, next in line" : "queued, \(n) ahead"
        }
        switch b.kind {
        case "agent": return "working"
        case "sleep": return "sleeping"
        case "wait": return "waiting"
        default: return "under way"
        }
    }
    private func aside(_ b: MobileWfBeat) -> String? {
        if b.status == "failed" { return MobileWfText.oneLine(b.detail ?? "failed") }
        if b.running { return nil }
        switch b.kind {
        case "agent": return b.said.map(MobileWfText.oneLine)
        case "ask":
            guard let q = run.questions.first(where: { $0.beat == b.name && $0.step == b.step }) else { return nil }
            if let c = q.answer {
                if q.answered_session != nil && q.answered_session == MobileWorkflowSession.id { return "You answered \(c)" }
                if let who = q.answered_by { return "\(who) answered \(c)" }
                return "Answered \(c)"
            }
            if let by = q.withdrawn_by { return "withdrawn by \(by)" }
            return "nobody answered"
        case "run":
            guard let cid = b.child_run, let child = all.first(where: { $0.id == cid }) else { return nil }
            return child.now(all)
        default:
            return b.said.map(MobileWfText.oneLine)
        }
    }
    private func time(_ b: MobileWfBeat) -> String? { b.running ? nil : MobileWfText.duration(b.end_ms - b.start_ms) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(MobileWfFeedRow.feed(run.steps)) { row in
                switch row {
                case .quick(let steps):
                    let names = steps.map(\.name)
                    let name = names.count <= 2 ? names.joined(separator: " · ")
                        : "\(names.prefix(2).joined(separator: " · ")) and \(names.count - 2) more"
                    line(tone: .done, name: name, aside: nil, failed: false, verb: nil, verbTone: .working,
                         time: MobileWfText.duration((steps.last?.end_ms ?? 0) - (steps.first?.start_ms ?? 0)), sub: false) { onOpen(row) }
                case .beat(let b):
                    beatRow(b, sub: false) { onOpen(.beat(b)) }
                    under(b)
                case .together(let beats):
                    together(beats)
                }
            }
            if run.status == "running" && !run.steps.contains(where: { $0.running }) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.mini)
                    Text("working").textFont(13).foregroundStyle(MStyle.primary)
                }
                .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder private func under(_ b: MobileWfBeat) -> some View {
        if let q = question(b) { renderQuestion(q).padding(.leading, 24).padding(.vertical, 6) }
        if let pause, b.status == "failed" { pause.padding(.leading, 24).padding(.vertical, 6) }
    }

    private func together(_ beats: [MobileWfBeat]) -> some View {
        let running = beats.filter { $0.running && $0.status == "running" }.count
        let working = beats.contains { $0.status == "running" && !["sleep", "wait"].contains($0.kind) }
        let start = beats.map(\.start_ms).min() ?? 0
        let end = beats.map(\.end_ms).max() ?? 0
        let t: MobileWfTone = beats.contains(where: asks) ? .input : working ? .working
            : beats.contains(where: \.running) ? .quiet : beats.contains { $0.status == "failed" } ? .failed : .done
        return VStack(alignment: .leading, spacing: 0) {
            line(tone: t, name: "\(beats.count) in parallel", aside: nil, failed: false,
                 verb: working ? "\(running) running" : nil, verbTone: .working,
                 time: beats.contains(where: \.running) ? nil : MobileWfText.duration(end - start), sub: false, action: nil)
            ForEach(Array(beats.enumerated()), id: \.element.name) { i, b in
                VStack(alignment: .leading, spacing: 0) {
                    beatRow(b, sub: true) { onOpen(.beat(b)) }
                    under(b)
                }
                .overlay(alignment: .topLeading) {
                    // Branche : un trait vertical relie les sous-étapes au groupe.
                    Rectangle().fill(MStyle.border).frame(width: 2)
                        .frame(maxHeight: i == beats.count - 1 ? 18 : .infinity, alignment: .top)
                        .padding(.leading, 3)
                }
            }
        }
    }

    private func beatRow(_ b: MobileWfBeat, sub: Bool, action: @escaping () -> Void) -> some View {
        let isAsk = asks(b)
        return line(tone: tone(b), name: b.child_title ?? b.name, aside: aside(b), failed: b.status == "failed", verb: verb(b),
                    verbTone: isAsk ? .input : (["sleep", "wait"].contains(b.kind) || b.status == "queued") ? .quiet : .working,
                    time: time(b), sub: sub, action: action)
    }

    private func line(tone: MobileWfTone, name: String, aside: String?, failed: Bool, verb: String?, verbTone: MobileWfTone,
                      time: String?, sub: Bool, action: (() -> Void)?) -> some View {
        let content = HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(tone.color).frame(width: 8, height: 8).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).textFont(sub ? 14 : 15, weight: .medium).foregroundStyle(MStyle.fg).lineLimit(1)
                if let aside {
                    Text(aside).textFont(12).foregroundStyle(failed ? MStyle.danger : MStyle.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if let verb { Text(verb).textFont(12, weight: .medium).foregroundStyle(verbTone.color) }
            if let time { Text(time).textFont(12).monospacedDigit().foregroundStyle(MStyle.muted) }
        }
        .padding(.vertical, 8).padding(.leading, sub ? 24 : 0)
        .contentShape(Rectangle())
        return Group {
            if let action {
                Button(action: action) { content }.buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Opens the step")
            } else {
                content.accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - Écran d'un run

struct MobileWfStepSheetItem: Identifiable { let id: String; let title: String; let beat: String?; let quick: [String] }

struct MobileWorkflowRunScreen: View {
    @Bindable var store: FondationStoreViewModel
    let runId: String
    @State private var run: MobileWfRun?
    @State private var all: [MobileWfRun] = []
    @State private var loaded = false
    @State private var reasons: [String: (for: String, text: String)] = [:]
    @State private var busy: String?
    @State private var confirmCancel = false
    @State private var failure: (title: String, detail: String)?
    @State private var sheet: MobileWfStepSheetItem?
    @State private var childRoute: MobileWorkflowRoute?

    private var client: MobileWorkflowsClient { MobileWorkflowsClient(base: store.baseURL) }

    var body: some View {
        Group {
            if let run {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        header(run)
                        if !MobileThreadB2Scopes.shared.canOperateThread {
                            Text("This connection can read runs but not answer them.").textFont(13).foregroundStyle(MStyle.muted)
                        }
                        if run.steps.isEmpty, let q = run.openQuestion { questionCard(run, q) }
                        if (run.status == "stopped" || (run.status == "failed" && !run.steps.contains { $0.status == "failed" })) {
                            pauseCard(run)
                        }
                        MobileWorkflowTimeline(
                            run: run, all: all,
                            question: { b in run.openQuestions.first { $0.beat == b.name && $0.step == b.step } },
                            renderQuestion: { q in AnyView(questionCard(run, q)) },
                            pause: run.status == "failed" ? AnyView(pauseCard(run)) : nil,
                            onOpen: open
                        )
                        // Un run fini autrement qu'en « completed » dit comment.
                        if let end = endWord(run) {
                            HStack(spacing: 8) {
                                Circle().fill(MStyle.muted).frame(width: 8, height: 8)
                                Text(end).textFont(15, weight: .medium).foregroundStyle(MStyle.muted)
                                if let d = run.detail { Text(d).textFont(13).foregroundStyle(MStyle.tertiary).lineLimit(2) }
                            }
                            .padding(.horizontal, 4)
                        }
                    }
                    .padding(16).padding(.bottom, 80)
                }
            } else if loaded {
                state("This run is not in the list", "It may be older than the runs this server still lists.")
            } else {
                state("Loading the run…", "One moment.")
            }
        }
        .background(MStyle.screen)
        .navigationTitle(run?.workflow ?? "Run")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let run, !["cancelled", "completed"].contains(run.status) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel run", role: .destructive) { confirmCancel = true }
                        .disabled(busy != nil)
                }
            }
        }
        .alert("Cancel this run?", isPresented: $confirmCancel) {
            Button("Keep it", role: .cancel) {}
            Button("Cancel run", role: .destructive) { act("cancel", failTitle: "Could not cancel the run") }
        } message: {
            Text("Its agents stop and the run cannot be resumed.")
        }
        .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure?.detail ?? "") }
        .sheet(item: $sheet) { item in
            MobileWorkflowStepSheet(store: store, runId: runId, item: item) { thread in
                sheet = nil
                openThread(thread)
            } onOpenRun: { child in
                sheet = nil
                childRoute = MobileWorkflowRoute(id: child)
            }
            .presentationDetents([.medium, .large])
        }
        .navigationDestination(item: $childRoute) { r in MobileWorkflowRunScreen(store: store, runId: r.id) }
        .task {
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func open(_ row: MobileWfFeedRow) {
        switch row {
        case .quick(let steps):
            sheet = MobileWfStepSheetItem(id: "q" + steps.map(\.name).joined(), title: steps.map(\.name).joined(separator: " · "),
                                          beat: nil, quick: steps.map(\.name))
        case .beat(let b):
            sheet = MobileWfStepSheetItem(id: "b\(b.step)\(b.name)", title: b.name, beat: b.name, quick: [])
        case .together: break
        }
    }

    private func openThread(_ id: String) {
        NotificationCenter.default.post(name: .mobileWorkflowOpenThread, object: id)
    }

    private func reload() async {
        if let r = await client.runs() { all = r; run = r.first { $0.id == runId } }
        loaded = true
    }

    private func state(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
            Text(detail).textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(32)
    }

    private func header(_ run: MobileWfRun) -> some View {
        let st = run.state(all)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                MobileWorkflowChip(name: run.workflow)
                Text(run.file).textFont(13).foregroundStyle(MStyle.muted)
                Spacer()
                Text(st.word).textFont(13, weight: .medium).foregroundStyle(st.color)
            }
            Text("\(run.workflow) · started \(FStyle.relative(run.started_ms))").textFont(12).foregroundStyle(MStyle.muted)
            if let s = run.subject {
                Text(s.kind == "issue" ? "Issue #\(s.number)\(s.title.map { " · \($0)" } ?? "")" : "Pull request #\(s.number)")
                    .textFont(13).foregroundStyle(MStyle.muted)
            }
        }
    }

    private func card<C: View>(tone: Color? = nil, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(MStyle.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(tone?.opacity(0.4) ?? MStyle.border, lineWidth: 1))
    }

    /// QuestionCard.
    private func questionCard(_ run: MobileWfRun, _ q: MobileWfQuestion) -> some View {
        let key = q.beat ?? q.title
        let asked = q.asked_ms ?? run.updated_ms
        let reason = reasons[key]
        return card(tone: MStyle.warning) {
            HStack(spacing: 6) {
                Text("Needs you").textFont(12, weight: .medium).foregroundStyle(MStyle.warning)
                Text("asked \(FStyle.relative(asked))").textFont(12).foregroundStyle(MStyle.muted)
            }
            Text(q.title).textFont(16, weight: .medium).foregroundStyle(MStyle.fg)
            if let body = q.body { Text(body).textFont(14).foregroundStyle(MStyle.muted) }
            ForEach(Array(q.options.enumerated()), id: \.element.value) { i, c in
                VStack(alignment: .leading, spacing: 4) {
                    Button { choose(run, q, c) } label: {
                        HStack {
                            if busy == key + c.value { ProgressView().controlSize(.small) }
                            Text(c.value).textFont(15, weight: .medium)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .foregroundStyle(i == 0 ? MStyle.onPrimary : MStyle.fg)
                        .background(i == 0 ? MStyle.primary : MStyle.overlay.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy != nil && busy != key + c.value)
                    if let d = c.description { Text(d).textFont(12).foregroundStyle(MStyle.muted) }
                }
            }
            if let reason {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Why, in a sentence. It goes with whichever answer you pick.",
                              text: Binding(get: { reasons[key]?.text ?? "" }, set: { reasons[key] = (reason.for, $0) }), axis: .vertical)
                        .textFont(14).padding(10)
                        .background(MStyle.overlay.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Reason for \(q.title)")
                        .disabled(busy != nil)
                    if reason.text.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("\(reason.for) needs a reason.").textFont(12).foregroundStyle(MStyle.muted)
                    }
                }
            }
            if let thread = q.thread_id {
                Button("Ask the agent first") { openThread(thread) }
                    .textFont(14, weight: .medium).foregroundStyle(MStyle.primary)
            }
        }
    }

    private func endWord(_ run: MobileWfRun) -> String? {
        if run.isSkipped { return "Skipped" }
        switch run.status {
        case "stopped": return "Stopped"
        case "cancelled": return "Cancelled"
        case "skipped": return "Skipped"
        default: return nil
        }
    }

    private func choose(_ run: MobileWfRun, _ q: MobileWfQuestion, _ c: MobileWfChoice) {
        guard MobileThreadB2Scopes.shared.canOperateThread else { return }
        let key = q.beat ?? q.title
        let text = reasons[key]?.text ?? ""
        // Un choix qui exige une raison ouvre d'abord le champ.
        if c.needs_reason && text.trimmingCharacters(in: .whitespaces).isEmpty {
            reasons[key] = (c.value, text)
            return
        }
        busy = key + c.value
        Task {
            if let err = await client.act(run.id, "answer", choice: c.value, reason: text, step: q.beat) {
                failure = ("Could not send the answer", err)
            } else { reasons[key] = nil }
            busy = nil
            await reload()
        }
    }

    private func pauseCard(_ run: MobileWfRun) -> some View {
        card(tone: MStyle.danger) {
            Text("Paused").textFont(14, weight: .medium).foregroundStyle(MStyle.danger)
            Text(run.detail ?? "A step failed.").textFont(14).foregroundStyle(MStyle.fg)
            Text(run.unregistered == true ? "It cannot go on until its workflow version is registered again."
                 : run.resumes_at_ms == nil ? "It waits for you to resume it." : "It tries again by itself, or resume it now.")
                .textFont(12).foregroundStyle(MStyle.muted)
            Button { act("resume", failTitle: "Could not resume the run") } label: {
                Text("Resume now").textFont(15, weight: .medium).foregroundStyle(MStyle.onPrimary)
                    .frame(maxWidth: .infinity).padding(.vertical, 11)
                    .background(MStyle.primary.opacity(run.unregistered == true ? 0.4 : 1), in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(busy != nil || run.unregistered == true)
        }
    }

    private func act(_ action: String, failTitle: String) {
        guard let run else { return }
        busy = action
        Task {
            if let err = await client.act(run.id, action) { failure = (failTitle, err) }
            busy = nil
            await reload()
        }
    }
}

// MARK: - Feuille d'une étape (WorkflowStepSheet + BeatCard)

struct MobileWorkflowStepSheet: View {
    @Bindable var store: FondationStoreViewModel
    let runId: String
    let item: MobileWfStepSheetItem
    let onOpenThread: (String) -> Void
    let onOpenRun: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var run: MobileWfRun?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let run, !item.quick.isEmpty {
                        card {
                            ForEach(item.quick, id: \.self) { name in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name).textFont(14, weight: .medium).foregroundStyle(MStyle.fg)
                                    if let said = run.steps.first(where: { $0.name == name })?.said, said != name {
                                        Text(said).textFont(14).foregroundStyle(MStyle.muted)
                                    }
                                }
                            }
                        }
                    } else if let run, let beat = run.steps.last(where: { $0.name == item.beat }) {
                        beatCard(run, beat)
                    } else {
                        Text(error ?? "Loading the step…").textFont(14).foregroundStyle(MStyle.muted)
                            .frame(maxWidth: .infinity).padding(.top, 24)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8)
            }
            .background(MStyle.screen)
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
        .task {
            // Petite attente : la feuille montre son état de chargement pendant la requête.
            if MobileListsDebug.flag("FONDATION_WF_SLOW_STEP") { try? await Task.sleep(for: .seconds(3)) }
            while !Task.isCancelled {
                if let all = await MobileWorkflowsClient(base: store.baseURL).runs() {
                    run = all.first { $0.id == runId }
                    if run == nil { error = "This run is not in the list" }
                } else if run == nil { error = "Could not load the run" }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(MStyle.card, in: RoundedRectangle(cornerRadius: 14))
    }

    private func beatCard(_ run: MobileWfRun, _ beat: MobileWfBeat) -> some View {
        let q = beat.kind == "ask" ? run.questions.first { $0.beat == beat.name && $0.step == beat.step } : nil
        let running = beat.running
        return card {
            HStack {
                Spacer()
                Text(running ? "Working" : beat.status == "failed" ? "Failed" : "Done")
                    .textFont(12).foregroundStyle(beat.status == "failed" ? MStyle.danger : MStyle.muted)
            }
            if let q, let c = q.answer {
                Text(q.reason.map { "Answered \(c): \($0)" } ?? "Answered \(c)").textFont(14).foregroundStyle(MStyle.fg)
                if let at = q.answered_ms {
                    let when = FStyle.relative(at)
                    Text(q.answered_session != nil && q.answered_session == MobileWorkflowSession.id ? "by you, \(when)"
                         : q.answered_by.map { "by \($0), \(when)" } ?? "answered \(when)")
                        .textFont(12).foregroundStyle(MStyle.muted)
                }
            }
            if let q, let by = q.withdrawn_by {
                Text(q.withdrawn_reason.map { "Withdrawn by \(by): \($0)" } ?? "Withdrawn by \(by).")
                    .textFont(14).foregroundStyle(MStyle.fg)
            }
            if let child = beat.child_title { Text(child).textFont(14).foregroundStyle(MStyle.muted).lineLimit(2) }
            if let said = beat.said, beat.kind != "note" || said != beat.name {
                Text(said).textFont(14).foregroundStyle(MStyle.fg)
            }
            if beat.status == "failed", let d = beat.detail { Text(d).textFont(14).foregroundStyle(MStyle.danger) }
            if q == nil, let p = beat.provider {
                HStack { Text("Provider").foregroundStyle(MStyle.muted); Spacer(); Text(p).foregroundStyle(MStyle.fg) }
                    .textFont(13)
            }
            if beat.thread_id != nil || beat.child_run != nil {
                HStack(spacing: 8) {
                    if let t = beat.thread_id {
                        Button(running ? "Watch live" : "Transcript") { onOpenThread(t) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    if let c = beat.child_run {
                        Button("Open run") { onOpenRun(c) }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                .padding(.top, 4)
            }
        }
    }
}

// MARK: - Section "Workflow runs" d'une issue (WorkflowRunsAbout)

struct MobileWorkflowRunsAbout: View {
    @Bindable var store: FondationStoreViewModel
    /// `issue:58` ou `pull_request:12`.
    let subject: String
    @State private var runs: [MobileWfRun] = []
    @State private var all: [MobileWfRun] = []

    var body: some View {
        VStack(spacing: 0) { // not a Group: an empty one never runs its .task
            if !runs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Workflow runs").textFont(13, weight: .semibold).foregroundStyle(MStyle.muted)
                    ForEach(runs) { r in
                        let st = r.state(all)
                        NavigationLink(value: MobileWorkflowRoute(id: r.id)) {
                            HStack(spacing: 8) {
                                MobileWorkflowChip(name: r.workflow)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.workflow).textFont(14).foregroundStyle(MStyle.fg).lineLimit(2)
                                    if let q = r.openQuestion {
                                        Text(q.title).textFont(11).foregroundStyle(MStyle.muted).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 4)
                                Text(st.word).textFont(12, weight: .medium).foregroundStyle(st.color)
                                Image(systemName: "chevron.right").glyphFont(12).foregroundStyle(MStyle.chevron)
                            }
                            .padding(12)
                            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(r.workflow), \(st.word)")
                    }
                }
                .padding(.bottom, 20) // its own gap: hidden, it takes no room on the page
            }
        }
        .navigationDestination(for: MobileWorkflowRoute.self) { r in MobileWorkflowRunScreen(store: store, runId: r.id) }
        .task {
            let c = MobileWorkflowsClient(base: store.baseURL)
            while !Task.isCancelled {
                if let r = await c.runs(subject: subject) { runs = r }
                if let a = await c.runs() { all = a }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}
