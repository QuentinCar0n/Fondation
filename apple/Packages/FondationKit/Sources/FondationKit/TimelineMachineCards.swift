import SwiftUI

// Cartes de la timeline qui parlent d'autres machines ou du worktree, libellés repris
// (ReadOnlyThreadTimeline, LinkMachineSelect, runtimeModeConfig) :
// - HandoffRequestCard : "Machine to continue on" (Choose a machine), Not now / Move / Link and move / Add project and move ;
// - LinkRequestCard + LinkReviewSheet : Decline / "Review link…" puis Machine, Address, Pairing code, Access,
//   Cancel / Back / Continue / Link / Use this link ;
// - WorktreeSetupCard : Setting up worktree…, étapes, Details / Open terminal / Work locally / Cancel ;
// - BackgroundSetupChip : "Background setup" ;
// - TimelineSkippedTurnsRow : "Load skipped turns" (trou dans la fenêtre chargée).

// MARK: - Modèles

/// Machine candidate d'une demande de handoff (miroir de `fondation_protocol::HandoffCandidate`).
public struct HandoffCandidate: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { environmentId }
    public let environmentId: String
    public let label: String
    public let linked: Bool
    public let hasProject: Bool
    public let canClone: Bool
    public let reason: String?

    public init(environmentId: String, label: String, linked: Bool, hasProject: Bool, canClone: Bool, reason: String? = nil) {
        self.environmentId = environmentId
        self.label = label
        self.linked = linked
        self.hasProject = hasProject
        self.canClone = canClone
        self.reason = reason
    }

    enum CodingKeys: String, CodingKey {
        case label, linked, reason
        case environmentId = "environment_id"
        case hasProject = "has_project"
        case canClone = "can_clone"
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        environmentId = try c.decode(String.self, forKey: .environmentId)
        label = try c.decode(String.self, forKey: .label)
        linked = try c.decodeIfPresent(Bool.self, forKey: .linked) ?? false
        hasProject = try c.decodeIfPresent(Bool.self, forKey: .hasProject) ?? false
        canClone = try c.decodeIfPresent(Bool.self, forKey: .canClone) ?? false
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }

    /// `Ey` : une machine avec une raison est désactivée, sauf si seul le projet manque et qu'on peut le cloner.
    public var selectable: Bool { reason == nil || (canClone && !hasProject) }
    /// `Ey` : "<label>: <reason>" quand l'option est désactivée.
    public var menuTitle: String { selectable || reason == nil ? label : "\(label): \(reason!)" }
}

/// Bouton principal de la carte de handoff (règle) :
/// clone possible et projet absent -> "Add project and move", machine non liée -> "Link and move", sinon "Move".
public enum HandoffMoveAction: String, Sendable, Equatable {
    case move = "move"
    case linkAndMove = "link_move"
    case addProjectAndMove = "clone_move"

    public static func `for`(_ c: HandoffCandidate?) -> HandoffMoveAction {
        guard let c else { return .move }
        if c.canClone && !c.hasProject { return .addProjectAndMove }
        return c.linked ? .move : .linkAndMove
    }

    public var title: String {
        switch self {
        case .move: "Move"
        case .linkAndMove: "Link and move"
        case .addProjectAndMove: "Add project and move"
        }
    }
}

/// Machine connue de l'app, pour le sélecteur "Machine" de la revue de lien.
public struct TimelineMachine: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let label: String
    public let linked: Bool
    public init(id: String, label: String, linked: Bool) {
        self.id = id
        self.label = label
        self.linked = linked
    }
}

private struct TimelineMachinesKey: EnvironmentKey { static let defaultValue: [TimelineMachine] = [] }
public extension EnvironmentValues {
    /// Machines liées connues (Mac : `store.peers`), lues par `LinkReviewSheet`.
    var timelineMachines: [TimelineMachine] {
        get { self[TimelineMachinesKey.self] }
        set { self[TimelineMachinesKey.self] = newValue }
    }
}

/// Niveaux d'accès (`runtimeModeConfig` + "Read only" de ConnectAgentSurface).
public enum LinkAccessLevel: String, CaseIterable, Sendable, Identifiable {
    case readOnly = "read-only"
    case supervised = "approval-required"
    case autoAcceptEdits = "auto-accept-edits"
    case auto
    case fullAccess = "full-access"
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .readOnly: "Read only"
        case .supervised: "Supervised"
        case .autoAcceptEdits: "Auto-accept edits"
        case .auto: "Auto"
        case .fullAccess: "Full access"
        }
    }
    public var detail: String {
        switch self {
        case .readOnly: "Read projects and chats. Cannot start, message or change anything."
        case .supervised: "Ask before commands and file changes."
        case .autoAcceptEdits: "Auto-approve edits, ask before other actions."
        case .auto: "Supported providers approve routine actions; others still ask."
        case .fullAccess: "Allow commands and edits without prompts."
        }
    }
    /// `Yc forWriting` : "Read only" absent quand l'accès doit permettre d'écrire.
    public static func options(forWriting: Bool) -> [LinkAccessLevel] {
        forWriting ? allCases.filter { $0 != .readOnly } : Array(allCases)
    }
}

struct LinkAccessPicker: View {
    @Binding var value: LinkAccessLevel
    var forWriting = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("What agents here may do there").textFont(11, weight: .medium)
            Menu {
                ForEach(LinkAccessLevel.options(forWriting: forWriting)) { lvl in
                    Button {
                        value = lvl
                    } label: {
                        Text(lvl.label)
                        Text(lvl.detail)
                    }
                }
            } label: {
                Text(value.label).textFont(12, weight: .medium)
            }
            .fixedSize()
            .accessibilityLabel("What agents here may do there: \(value.label)")
        }
    }
}

// MARK: - Handoff

struct HandoffRequestCard: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var selectedId: String?
    @State private var access: LinkAccessLevel = .supervised

    private var status: String { item.kind.status ?? "pending" }
    private var candidates: [HandoffCandidate] {
        let list = item.kind.candidates ?? []
        if !list.isEmpty { return list }
        // Ancien format : une seule machine nommée par l'agent, supposée liée.
        guard let t = item.kind.targetEnvId, !t.isEmpty else { return [] }
        return [HandoffCandidate(environmentId: t, label: t, linked: true, hasProject: true, canClone: false)]
    }
    private var selected: HandoffCandidate? {
        let id = selectedId ?? item.kind.targetEnvId
        return candidates.first { $0.environmentId == id && $0.selectable }
    }

    var body: some View {
        TimelineCardChrome {
            Text("Move this chat to another machine?")
                .textFont(13, weight: .semibold)
            Text("It moves with its conversation and its code, uncommitted changes included. This copy becomes read-only.")
                .textFont(12)
                .foregroundStyle(.secondary)
            if status == "pending" {
                HStack(spacing: 8) {
                    Text("Machine to continue on").textFont(12).foregroundStyle(.secondary)
                    Menu {
                        ForEach(candidates) { c in
                            Button(c.menuTitle) { selectedId = c.environmentId }
                                .disabled(!c.selectable)
                        }
                    } label: {
                        Text(selected?.label ?? "Choose a machine").textFont(12, weight: .medium)
                    }
                    .fixedSize()
                    .accessibilityLabel("Machine to continue on: \(selected?.label ?? "Choose a machine")")
                }
                if let s = selected, s.canClone && !s.hasProject {
                    Text("No project is available on this machine.")
                        .textFont(11).foregroundStyle(.secondary)
                }
                if let s = selected, !s.linked {
                    Text("This machine is not linked to \(s.label) yet. Moving the chat links them first, with a code this device creates there. Choose what agents here may do there.")
                        .textFont(11).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    LinkAccessPicker(value: $access, forWriting: true)
                }
                Text("Only someone who can run agents on this machine can move it or decline.")
                    .textFont(11)
                    .foregroundStyle(.tertiary)
                HStack(spacing: 8) {
                    Spacer()
                    TimelineCardButton(title: "Not now") {
                        callbacks.onRequestAction(.handoff(requestId: item.kind.requestId ?? "", action: "decline", targetEnvId: nil))
                    }
                    // Agit sur une autre machine : jamais pressé par les robots de preuve.
                    let action = HandoffMoveAction.for(selected)
                    TimelineCardButton(title: action.title, primary: true, disabled: selected == nil) {
                        callbacks.onRequestAction(.handoff(requestId: item.kind.requestId ?? "", action: action.rawValue,
                                                           targetEnvId: selected?.environmentId))
                    }
                }
            } else {
                Text(status == "declined" ? "Not moved" : "Moving to \(status.replacingOccurrences(of: "accepted:", with: ""))")
                    .textFont(12, weight: .medium)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Lien

struct LinkRequestCard: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var reviewing = false

    var body: some View {
        #if os(iOS)
        // [ios-threads] Carte et feuille propres au mobile (MobileThreadLinkRequest.swift).
        MobileLinkRequestCard(item: item, callbacks: callbacks)
        #else
        macBody
        #endif
    }

    private var macBody: some View {
        TimelineCardChrome {
            Text("Link a machine?")
                .textFont(13, weight: .semibold)
            Text(item.kind.hint ?? "")
                .textFont(12)
                .foregroundStyle(.secondary)
            if let ok = item.kind.approved {
                Text(ok ? "Linked" : "Declined").textFont(12, weight: .medium).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Spacer()
                    TimelineCardButton(title: "Decline") {
                        callbacks.onRequestAction(.link(requestId: item.kind.requestId ?? "", approved: false))
                    }
                    TimelineCardButton(title: "Review link…", primary: true) { reviewing = true }
                }
            }
        }
        .sheet(isPresented: $reviewing) {
            LinkReviewSheet(item: item, callbacks: callbacks) { reviewing = false }
        }
    }
}

/// Dialogue "Link a machine" : étape Machine puis étape Access.
struct LinkReviewSheet: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    let dismiss: () -> Void
    @Environment(\.timelineMachines) private var machines
    @State private var step = "machine"
    @State private var choice: String?
    @State private var address = ""
    @State private var code = ""
    @State private var access: LinkAccessLevel = .supervised

    private static let another = "__another__"
    private var chosen: TimelineMachine? { machines.first { $0.id == choice } }
    private var alreadyLinked: Bool { chosen?.linked == true }
    private var targetName: String { chosen?.label ?? (address.isEmpty ? "the machine" : address) }
    private var canContinue: Bool {
        if choice == Self.another { return !address.trimmingCharacters(in: .whitespaces).isEmpty }
        return choice != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(chosen.map { "Link \($0.label)" } ?? "Link a machine")
                .textFont(15, weight: .semibold)
            Text("Agents here can then launch, message and wait on chats there. Revoke it in that machine's Sharing & access.")
                .textFont(12).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if step == "machine" {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Machine").textFont(11, weight: .medium)
                    ForEach(machines) { m in
                        machineRow(id: m.id, title: m.label, detail: m.linked ? "Linked" : "Not connected")
                    }
                    machineRow(id: Self.another, title: "Another address…", detail: nil)
                    if choice == Self.another {
                        Text("Address").textFont(11, weight: .medium).padding(.top, 4)
                        TextField("https://", text: $address)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Address")
                        Text("This app has no address for a machine that another machine can reach. Enter its https or Tailscale address.")
                            .textFont(11).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if alreadyLinked, let m = chosen {
                        Text("This environment is already linked to \(m.label). The agent can use that link as it is; change its access in Settings → Environments.")
                            .textFont(11).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pairing code").textFont(11, weight: .medium)
                    TextField("Paste the code", text: $code)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Pairing code")
                    Text("Create a link on \(targetName): Settings → Sharing & access → Authorized clients → Create link, then paste its code here.")
                        .textFont(11).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    LinkAccessPicker(value: $access)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                if step == "access" {
                    TimelineCardButton(title: "Back") { step = "machine" }
                } else {
                    TimelineCardButton(title: "Cancel") { dismiss() }
                }
                if alreadyLinked && step == "machine" {
                    TimelineCardButton(title: "Use this link", primary: true) {
                        callbacks.onRequestAction(.link(requestId: item.kind.requestId ?? "", approved: true))
                        dismiss()
                    }
                } else if step == "machine" {
                    TimelineCardButton(title: "Continue", primary: true, disabled: !canContinue) { step = "access" }
                } else {
                    // Lie deux machines : jamais pressé par les robots de preuve.
                    TimelineCardButton(title: "Link", primary: true, disabled: code.trimmingCharacters(in: .whitespaces).isEmpty) {
                        callbacks.onRequestAction(.link(requestId: item.kind.requestId ?? "", approved: true))
                        dismiss()
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 380, idealWidth: 440)
    }

    private func machineRow(id: String, title: String, detail: String?) -> some View {
        Button {
            choice = id
        } label: {
            HStack(spacing: 8) {
                Image(systemName: choice == id ? "largecircle.fill.circle" : "circle")
                    .glyphFont(12)
                    .foregroundStyle(choice == id ? FondationPalette.workingBlue : .secondary)
                Text(title).textFont(13, weight: .medium)
                Spacer()
                if let detail { Text(detail).textFont(11).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(choice == id ? .isSelected : [])
    }
}

// MARK: - Worktree setup

/// Instantané `WorktreeSetupSnapshot` (phase, étapes, script de setup).
public struct WorktreeSetupSnapshot: Sendable, Equatable {
    public struct Stage: Sendable, Equatable, Identifiable {
        public let id: String
        public var status: String
        public var detail: String?
        public var tail: [String] = []
        public init(id: String, status: String, detail: String? = nil, tail: [String] = []) {
            self.id = id
            self.status = status
            self.detail = detail
            self.tail = tail
        }
        /// `Att`.
        public var label: String {
            switch id {
            case "fetch": "Fetch base branch"
            case "checkout": "Check out files"
            case "submodules": "Init submodules"
            case "setup-script": "Run setup script"
            default: "Start agent"
            }
        }
    }
    public var phase: String
    public var branch: String?
    public var baseRef: String?
    public var worktreePath: String?
    public var setupScriptName: String?
    public var setupScriptCommand: String?
    public var stages: [Stage]
    public var error: String?
    /// Horodatages du démon (ms) : durée à droite de l'en-tête.
    public var startedAtMs: Int64?
    public var endedAtMs: Int64?

    public init(phase: String, branch: String?, baseRef: String?, worktreePath: String?,
                setupScriptName: String?, setupScriptCommand: String?, stages: [Stage], error: String? = nil) {
        self.phase = phase
        self.branch = branch
        self.baseRef = baseRef
        self.worktreePath = worktreePath
        self.setupScriptName = setupScriptName
        self.setupScriptCommand = setupScriptCommand
        self.stages = stages
        self.error = error
    }

    /// `bh`.
    public var headline: String {
        switch phase {
        case "running": "Setting up worktree…"
        case "done": stages.contains { $0.status == "failed" } ? "Setup script failed" : "Worktree ready"
        case "failed": "Worktree setup failed"
        default: "Worktree setup cancelled"
        }
    }

    /// `WorktreeSetupSummaryRow` : libellé de la ligne repliée quand le setup a échoué.
    public var summaryLabel: String? {
        switch phase {
        case "failed": "Worktree setup failed"
        case "cancelled": "Worktree setup cancelled"
        case "done" where stages.contains { $0.status == "failed" }: "Worktree ready, setup script failed"
        default: nil
        }
    }

    /// Instantané réel du démon (`GET /api/threads/{id}/worktree-setup`, worktree_setup.rs).
    public init?(json: [String: Any]) {
        guard let phase = json["phase"] as? String, let raw = json["stages"] as? [[String: Any]] else { return nil }
        self.init(phase: phase, branch: json["branch"] as? String, baseRef: json["base_ref"] as? String,
                  worktreePath: json["worktree_path"] as? String, setupScriptName: json["setup_script_name"] as? String,
                  setupScriptCommand: json["setup_script_command"] as? String,
                  stages: raw.compactMap { st in
                      guard let id = st["id"] as? String, let status = st["status"] as? String else { return nil }
                      return Stage(id: id, status: status, detail: st["detail"] as? String, tail: st["tail"] as? [String] ?? [])
                  },
                  error: json["error"] as? String)
        startedAtMs = (json["started_at_ms"] as? NSNumber)?.int64Value
        endedAtMs = (json["ended_at_ms"] as? NSNumber)?.int64Value
    }

    public var setupScriptRunning: Bool { stages.first { $0.id == "setup-script" }?.status == "running" }

    /// Instantané déduit du thread : un worktree lié = setup terminé ; script de setup du projet ou étape sautée.
    /// `FONDATION_WORKTREE_SETUP=running|failed|background` force une phase (débogage et preuves).
    public static func derive(thread: ThreadSummary, setupScript: String?, override: String? = nil) -> WorktreeSetupSnapshot? {
        let script = setupScript?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScript = !(script ?? "").isEmpty
        func stages(_ s: [String: String]) -> [Stage] {
            ["fetch", "checkout", "submodules", "setup-script", "agent"].map { id in
                Stage(id: id, status: s[id] ?? "done",
                      detail: s[id] == "skipped" ? nil : (id == "checkout" && s[id] == "running" ? "62%" : nil),
                      tail: id == "setup-script" && (s[id] == "running" || s[id] == "failed")
                        ? ["> \(script ?? "npm install")", "added 812 packages in 9s", "npm warn deprecated inflight@1.0.6"] : [])
            }
        }
        let base = WorktreeSetupSnapshot(
            phase: "done", branch: thread.branch, baseRef: "main", worktreePath: thread.worktreePath,
            setupScriptName: hasScript ? "Setup script" : nil, setupScriptCommand: hasScript ? script : nil,
            stages: stages(["submodules": "skipped", "setup-script": hasScript ? "done" : "skipped"]))
        switch override {
        case "running":
            var s = base
            s.phase = "running"
            s.stages = stages(["checkout": "running", "submodules": "pending", "setup-script": "pending", "agent": "pending"])
            return s
        case "failed":
            var s = base
            s.phase = "failed"
            s.error = "fatal: 'main' is not a commit and a branch 'fondation/demo' cannot be created from it"
            s.stages = stages(["fetch": "failed", "checkout": "pending", "submodules": "pending", "setup-script": "pending", "agent": "pending"])
            return s
        case "background":
            var s = base
            s.setupScriptName = "Setup script"
            s.setupScriptCommand = script ?? "npm install"
            s.stages = stages(["submodules": "skipped", "setup-script": "running"])
            return s
        default:
            return thread.worktreePath == nil ? nil : base
        }
    }
}

/// Carte `jh` (section "Worktree setup").
public struct WorktreeSetupCard: View {
    @Environment(\.colorScheme) private var scheme
    let snapshot: WorktreeSetupSnapshot
    var onOpenTerminal: (() -> Void)?
    var onWorkLocally: (() -> Void)?
    var onCancel: (() -> Void)?
    var embedded = false
    @State private var showDetails = false

    public init(snapshot: WorktreeSetupSnapshot, onOpenTerminal: (() -> Void)? = nil, onWorkLocally: (() -> Void)? = nil,
                onCancel: (() -> Void)? = nil, embedded: Bool = false) {
        self.snapshot = snapshot
        self.onOpenTerminal = onOpenTerminal
        self.onWorkLocally = onWorkLocally
        self.onCancel = onCancel
        self.embedded = embedded
    }

    private var running: Bool { snapshot.phase == "running" }
    private var setupStage: WorktreeSetupSnapshot.Stage? { snapshot.stages.first { $0.id == "setup-script" } }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !embedded && snapshot.phase != "done" || running {
                HStack {
                    Text(snapshot.headline)
                        .textFont(13)
                        .foregroundStyle(snapshot.phase == "failed" ? FondationPalette.diffRed : .secondary)
                    Spacer()
                }
                .padding(.bottom, 6)
                Divider()
            } else {
                Text(snapshot.headline).textFont(13).foregroundStyle(.secondary).padding(.bottom, 6)
            }
            ForEach(snapshot.stages) { st in
                stageRow(st)
                if st.id == "setup-script", st.status == "failed" || (st.status == "running" && !st.tail.isEmpty) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(st.tail.suffix(4).enumerated()), id: \.offset) { _, line in
                            Text(line).textFont(10.5, design: .monospaced).lineLimit(1)
                        }
                    }
                    .foregroundStyle(st.status == "failed" ? FondationPalette.diffRed : .secondary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(FondationPalette.codeBlock(scheme), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.leading, 26).padding(.bottom, 4)
                }
            }
            if snapshot.phase == "failed", let e = snapshot.error {
                Text(e).textFont(11).foregroundStyle(.secondary).padding(.leading, 26).padding(.top, 2)
            }
            HStack(spacing: 2) {
                actionButton(showDetails ? "chevron.down" : "chevron.right", "Details") { showDetails.toggle() }
                    .accessibilityAddTraits(showDetails ? .isSelected : [])
                if let onOpenTerminal, let s = setupStage, s.status != "pending" {
                    actionButton("terminal", "Open terminal", onOpenTerminal)
                }
                if let onWorkLocally { actionButton("laptopcomputer", "Work locally", onWorkLocally) }
                if let onCancel, running { actionButton("xmark", "Cancel setup", onCancel, accessibility: "Cancel worktree setup") }
            }
            .padding(.leading, 20).padding(.top, 2)
            if showDetails {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    detailRow("Branch", snapshot.branch)
                    detailRow("Base", snapshot.baseRef)
                    detailRow("Path", snapshot.worktreePath)
                    detailRow("Setup", snapshot.setupScriptCommand)
                }
                .padding(.leading, 26).padding(.top, 4)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Worktree setup")
    }

    private func stageRow(_ st: WorktreeSetupSnapshot.Stage) -> some View {
        let label = st.id == "setup-script" ? (snapshot.setupScriptName ?? st.label) : st.label
        let trailing: String? = st.status == "pending" ? nil : (st.status == "skipped" ? (st.detail ?? "skipped") : st.detail)
        return HStack(spacing: 8) {
            Group {
                switch st.status {
                case "done": Image(systemName: "checkmark")
                case "running": ProgressView().controlSize(.mini)
                case "failed": Image(systemName: "xmark").foregroundStyle(FondationPalette.diffRed)
                case "skipped": Image(systemName: "minus")
                case "warning": Image(systemName: "exclamationmark.triangle").foregroundStyle(FondationPalette.amber)
                default: Image(systemName: "circle")
                }
            }
            .textFont(10, weight: .semibold)
            .foregroundStyle(.secondary)
            .frame(width: 18)
            Text(label).textFont(12.5).lineLimit(1)
                .foregroundStyle(st.status == "failed" ? FondationPalette.diffRed : .primary)
            if let trailing { Text(trailing).textFont(11).foregroundStyle(.secondary).lineLimit(1) }
            Spacer()
        }
        .opacity(st.status == "pending" ? 0.4 : 1)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(trailing.map { "\(label) · \($0)" } ?? label)
    }

    @ViewBuilder private func detailRow(_ k: String, _ v: String?) -> some View {
        if let v, !v.isEmpty {
            GridRow {
                Text(k).textFont(11).foregroundStyle(.secondary)
                Text(v).textFont(11, design: .monospaced).textSelection(.enabled).lineLimit(1)
            }
        }
    }

    private func actionButton(_ icon: String, _ title: String, _ action: @escaping () -> Void,
                              accessibility: String? = nil) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).glyphFont(10)
                Text(title).textFont(11.5, weight: .medium)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).frame(minHeight: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility ?? title)
    }
}

/// Puce "Background setup" : le script de setup tourne encore après le démarrage de l'agent.
public struct BackgroundSetupChip: View {
    let snapshot: WorktreeSetupSnapshot
    var onOpenTerminal: (() -> Void)?
    @State private var open = false
    public init(snapshot: WorktreeSetupSnapshot, onOpenTerminal: (() -> Void)? = nil) {
        self.snapshot = snapshot
        self.onOpenTerminal = onOpenTerminal
    }
    public var body: some View {
        let name = snapshot.setupScriptName ?? "Setup script"
        Button { open.toggle() } label: {
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini).scaleEffect(0.7)
                Text("Background setup").textFont(11).lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).frame(minHeight: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Background setup is still running: \(name). Show setup progress.")
        .accessibilityAction { open.toggle() }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            WorktreeSetupCard(snapshot: snapshot, onOpenTerminal: onOpenTerminal, embedded: true)
                .padding(12)
                .frame(width: 380)
        }
    }
}

// MARK: - Trou de timeline

/// `Z2` : ligne pointillée "Load skipped turns" entre deux segments chargés.
public struct TimelineSkippedTurnsRow: View {
    let loading: Bool
    let onLoad: () -> Void
    public init(loading: Bool, onLoad: @escaping () -> Void) {
        self.loading = loading
        self.onLoad = onLoad
    }
    public var body: some View {
        Button(action: onLoad) {
            HStack(spacing: 10) {
                dashed
                Text(loading ? "Loading skipped turns…" : "Load skipped turns")
                    .textFont(12)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                dashed
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .padding(.bottom, 8)
        .accessibilityLabel(loading ? "Loading skipped turns…" : "Load skipped turns")
    }
    private var dashed: some View {
        Line().stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            .foregroundStyle(Color.primary.opacity(0.18))
            .frame(height: 1)
    }
    private struct Line: Shape {
        func path(in r: CGRect) -> Path { var p = Path(); p.move(to: CGPoint(x: 0, y: r.midY)); p.addLine(to: CGPoint(x: r.width, y: r.midY)); return p }
    }
}

/// Positions des trous : item dont l'ordinal ne suit pas celui du précédent (fenêtres non contiguës).
public enum TimelineGaps {
    /// id de l'item qui suit un trou -> (ordinal du dernier item avant le trou, ordinal de l'item).
    public static func find(_ items: [TurnItem]) -> [String: (after: UInt64, before: UInt64)] {
        var out: [String: (after: UInt64, before: UInt64)] = [:]
        for (a, b) in zip(items, items.dropFirst()) where b.ordinal > a.ordinal + 1 {
            out[b.id] = (a.ordinal, b.ordinal)
        }
        return out
    }
}

// MARK: - Libellés des groupes de travail (règles ReadOnlyThreadTimeline)

private struct TimelineWorkingRunIdKey: EnvironmentKey { static let defaultValue: String? = nil }
public extension EnvironmentValues {
    /// Run en cours du thread affiché : un raisonnement de ce run sans durée est "Thinking".
    var timelineWorkingRunId: String? {
        get { self[TimelineWorkingRunIdKey.self] }
        set { self[TimelineWorkingRunIdKey.self] = newValue }
    }
}

public enum TimelineWorkLabels {
    /// "Thinking" pendant le raisonnement, "Thought" ensuite.
    public static func reasoning(inProgress: Bool) -> String {
        // Thème Codex : libellés minuscules du Codex CLI.
        if FStyle.theme == .codex { return inProgress ? "thinking" : "thought" }
        return inProgress ? "Thinking" : "Thought"
    }
    /// En-tête d'un groupe de travail : « Working for 2s » ; Codex CLI « Working (2s) » puis « Worked for 2s ».
    public static func worked(running: Bool, duration: String) -> String {
        if FStyle.theme == .codex { return running ? "Working (\(duration))" : "Worked for \(duration)" }
        return running ? "Working for \(duration)" : "Worked for \(duration)"
    }
    /// The fold of a turn that still runs, in Simple mode: what it does now ("Running 1 command"), or did so far
    /// ("Ran 2 commands") once every step has ended. Never "Working": the live line under the chat says that.
    public static func soFar(_ stats: TimelineWorkStats) -> String {
        let words = stats.sentence(now: stats.running > 0)
        return words.isEmpty ? "Steps" : words
    }
    /// Police des libellés de statut : monospaced pour Codex.
    public static func statusFont(_ size: CGFloat, _ weight: Font.Weight = .regular) -> TextFont {
        .scaled(size, weight: weight, design: FStyle.theme == .codex ? .monospaced : .default)
    }
    /// `jp` : résumé replié = détail sur une ligne, ou "Thought".
    public static func reasoningSummary(_ text: String?) -> String? {
        let t = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return t.isEmpty ? nil : t
    }
    /// "Compacting context" (actif) / "Context compaction" + "<before> → <after> tokens".
    public static func compaction(active: Bool, before: UInt64?, after: UInt64?) -> String {
        let title = active ? "Compacting context" : "Context compaction"
        guard let b = before, b > 0 else { return title }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        let fb = f.string(from: NSNumber(value: b)) ?? "\(b)"
        let fa = f.string(from: NSNumber(value: after ?? 0)) ?? "\(after ?? 0)"
        return "\(title) \(fb) → \(fa) tokens"
    }
}

extension EnvironmentValues {
    /// Last step of an open running fold: a thought there shows its text while it streams (#7).
    @Entry public var timelineLiveStepId: String?
}

/// Ligne de raisonnement : repliée = "Thought" / "Thinking" suivi du résumé en ligne ; dépliée = texte complet.
struct TimelineReasoningRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let inProgress: Bool
    @Environment(\.timelineLiveStepId) private var liveStepId
    /// The reader's own choice; without one, the thought being written shows its text as it streams.
    @State private var choice: Bool?
    private var expanded: Bool { choice ?? (inProgress && liveStepId == item.id) }

    var body: some View {
        let label = TimelineWorkLabels.reasoning(inProgress: inProgress)
        let summary = TimelineWorkLabels.reasoningSummary(item.kind.text)
        VStack(alignment: .leading, spacing: 4) {
            Button { choice = !expanded } label: {
                HStack(spacing: 6) {
                    Text(label)
                        .textFont(TimelineWorkLabels.statusFont(12.5, .medium))
                        .italic(FStyle.theme == .codex)
                        .foregroundStyle(.secondary)
                    if !expanded, let summary {
                        Text(summary).textFont(12.5).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                    }
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .glyphFont(9.5)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded || summary == nil ? label : "\(label) \(summary!)")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("fd.reasoning.row")
            if expanded {
                Text(item.kind.text ?? "")
                    .textFont(12)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(FondationPalette.codeBlock(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

/// Foot of the timeline while the context is compacted: the same live line as a turn, with its own words.
public struct TimelineCompactingFooter: View {
    @UIModeSetting private var mode
    let page: TimelinePage
    let shownItems: [TurnItem]
    private var thread: ThreadSummary { page.thread }
    /// `shownItems`: the items of the chat after its filter; the steps of the turn stay behind the chevron.
    public init(page: TimelinePage, shownItems: [TurnItem]) {
        self.page = page
        self.shownItems = shownItems
    }
    public var body: some View {
        // FONDATION_FORCE_RUNSTATE=compacting : état figé pour les preuves (le compactage réel dure moins d'une seconde en replay).
        if thread.runState.kind == "compacting" || ProcessInfo.processInfo.environment["FONDATION_FORCE_RUNSTATE"] == "compacting" {
            // In Advanced mode the steps have their own header.
            FPageActivityRow(page: page, shownItems: FActivity.usesActivityRow(mode) ? shownItems : [],
                             words: TimelineWorkLabels.compaction(active: true, before: nil, after: nil))
        }
    }
}

public enum TimelineDebug {
    /// Run "en cours" pour les libellés : le vrai run du thread, ou `FONDATION_FORCE_WORKING_RUN` (preuves).
    public static func workingRunId(_ page: TimelinePage?) -> String? {
        if let forced = ProcessInfo.processInfo.environment["FONDATION_FORCE_WORKING_RUN"] { return forced }
        guard let p = page, p.thread.runState.isWorking else { return nil }
        return p.thread.runState.runId
    }
}

private struct TimelineRetryWorkspaceKey: EnvironmentKey { static let defaultValue: (@MainActor () -> Void)? = nil }
public extension EnvironmentValues {
    /// "Retry" de la ligne "Run interrupted" : fourni quand la préparation
    /// du worktree a échoué.
    var timelineRetryWorkspace: (@MainActor () -> Void)? {
        get { self[TimelineRetryWorkspaceKey.self] }
        set { self[TimelineRetryWorkspaceKey.self] = newValue }
    }
}

/// `run_interrupt_result` : "Run interrupted" + détail, bouton "Retry" si la préparation peut être relancée.
struct TimelineRunInterruptedRow: View {
    let message: String?
    @Environment(\.timelineRetryWorkspace) private var retry
    var body: some View {
        VStack(spacing: 4) {
            TimelineLifecycleRow(icon: "stop.circle", label: "Run interrupted", detail: message)
            if let retry {
                Button("Retry") { retry() }
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Retry")
            }
        }
    }
}

// MARK: - HTML render

/// Cadre HTML de la timeline : bouton "Open full screen" (survol sur Mac, toujours visible sur iOS),
/// plein écran avec "Exit full screen".
struct HTMLRenderBlock: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let html: String
    let height: CGFloat
    @State private var hovering = false
    @State private var fullScreen = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            InlineHTMLView(html: html)
                .frame(height: height)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(title)
            Button { fullScreen = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .glyphFont(11, weight: .medium)
                    .frame(width: 24, height: 24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open full screen")
            .accessibilityLabel("Open full screen")
            .padding(8)
            #if os(macOS)
            .opacity(hovering ? 1 : 0.001)
            #endif
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
        .onHover { hovering = $0 }
        #if os(macOS)
        .sheet(isPresented: $fullScreen) { fullScreenView.frame(minWidth: 1100, minHeight: 760) }
        #else
        .fullScreenCover(isPresented: $fullScreen) { fullScreenView }
        #endif
    }

    private var fullScreenView: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).textFont(13, weight: .medium).lineLimit(1)
                Spacer()
                Button { fullScreen = false } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left").glyphFont(12, weight: .medium)
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Exit full screen")
                .accessibilityLabel("Exit full screen")
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12).frame(minHeight: 40)
            Divider()
            InlineHTMLView(html: html)
        }
    }
}
