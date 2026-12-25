// Copie iOS des icônes et du regroupement du timeline de FondationMac/Sources/MacChrome.swift
// (MacChrome.swift importe AppKit). Garder synchronisé avec la source Mac.
import FondationKit
import SwiftUI

enum TimelineBlock: Identifiable {
    case item(TurnItem)
    case work(runId: String, items: [TurnItem], durationMs: Int64, running: Bool)
    /// [threads-B] Consecutive subagent cards of a run, outside the fold.
    case agents(runId: String, items: [TurnItem])
    /// Artifacts of one message, drawn together (#30).
    case artifacts([TurnItem])

    /// Premier élément du bloc (ligne "skipped turns" placée avant lui).
    var firstItemId: String? {
        switch self {
        case .item(let i): return i.id
        case .work(_, let items, _, _): return items.first?.id
        case .agents(_, let items), .artifacts(let items): return items.first?.id
        }
    }

    var id: String {
        switch self {
        case .item(let i): return i.id
        case .work(let r, let items, _, _): return TimelinePlanRows.foldId(r, items)
        case .agents(let r, let items): return "agents_\(r)_\(items.first?.id ?? "")"
        case .artifacts(let items): return items.first?.id ?? "artifacts"
        }
    }

    /// Mémo du dernier regroupement (perf.md) : le body du thread est réévalué à chaque changement
    /// du store, et `build` reparcourait toute la page (O(n)) à chaque fois, défilement compris.
    @MainActor private static var memoKey: MemoKey?
    @MainActor private static var memoValue: [TimelineBlock] = []
    /// [bots] Replies a bot wrote on its own in the last page built: shown with "✦ Proactive".
    @MainActor static var proactiveIds: Set<String> = []
    private struct MemoKey: Equatable {
        let count: Int, firstId: String?, lastId: String?, lastUpdated: Int64?, lastTextCount: Int?, running: String?, ended: String?
        /// How the running turn's steps show: fold, hidden or opened from the working row (Simple mode).
        let runningWork: TimelineRunningWork
        /// [ios-threads] Newest update anywhere in the page: an answered card in the middle of the thread
        /// (LinkRequest "Declined", approval decision) changes it without touching the last item.
        let maxUpdated: Int64
        /// Settings > Appearance > Tool calls in chat (`MobilePref.toolCalls`).
        let toolCalls: String
    }

    /// The turn that ran last: its end comes a frame before its checkpoint (`TimelinePlanRows.split`).
    @MainActor private static var ranLast: String?

    @MainActor
    static func cached(_ items: [TurnItem], workingRunId: String?) -> [TimelineBlock] {
        if let workingRunId { ranLast = workingRunId }
        let ended = workingRunId == nil ? ranLast : nil
        let key = MemoKey(count: items.count, firstId: items.first?.id, lastId: items.last?.id,
                          lastUpdated: items.last?.updatedAtMs, lastTextCount: items.last?.kind.text?.utf8.count,
                          running: workingRunId, ended: ended, runningWork: .current(runId: workingRunId), maxUpdated: items.reduce(Int64.min) { max($0, $1.updatedAtMs) },
                          toolCalls: UserDefaults.standard.string(forKey: MobilePref.toolCalls.key) ?? MobileToolCalls.defaultValue)
        if key == memoKey { return memoValue }
        // [bots] A bot's heartbeat invites and quiet checks are folded (BotProactiveTimeline);
        // nothing changes in a thread without them. Then the tool calls the setting hides leave.
        let folded = BotProactiveTimeline.fold(MobileToolCalls.visible(items, stored: key.toolCalls, workingRunId: workingRunId))
        let v = build(folded.items, workingRunId: workingRunId, runningWork: key.runningWork, endedRunId: ended)
        memoKey = key
        memoValue = v
        proactiveIds = folded.proactiveIds
        return v
    }

    static func build(_ items: [TurnItem], workingRunId: String?, runningWork: TimelineRunningWork = .fold, endedRunId: String? = nil) -> [TimelineBlock] {
        // Identical failures in a row show once, with a count (TimelineFailureStreaks, FondationKit).
        // One plan per turn, its latest state, and an open one follows the last message (PlanCard.swift).
        let planned = TimelinePlanRows.arranged(TimelineFailureStreaks.visible(items), workingRunId: workingRunId)
        var out: [TimelineBlock] = []
        var i = 0
        // Run start = the user message that opened it: Claude may send its whole reply at once,
        // so the run's own items can span only a few ms ("Worked for 368ms" after 30 s of work).
        var runStart: [String: Int64] = [:]
        let standalone: Set<String> = [
            "user_message", "approval_request", "user_input_request", "secret_request",
            // EXTRA Fondation: browser intervention card (captcha, password, 2FA), its own row.
            "browser_intervention",
            "proposed_plan", "error", "context_compaction", "html_visual", "media", "thread_created",
            // Cartes de demande et lignes de cycle de vie, hors du pli "Worked for".
            "feedback_request", "handoff_request", "link_request", "compaction", "fork", "run_interrupt_result",
            // Ouverture de workflow et thread créé
            // (même liste que le Mac, MacChrome.swift) : hors du pli "Worked for".
            "created_thread", "workflow_opening",
            // [threads-B] Provider change divider, its own row.
            "handoff",
            // #12: a sub-agent's result card in a coordinator chat. #28: news of other chats.
            "subagent_report", "chat_updates",
        ]
        let items = ArtifactRows.arranged(planned) {
            standalone.contains($0.kind.type) || $0.isMcpCard || $0.isFreshSessionDivider || ["assistant_message", "subagent"].contains($0.kind.type)
        }
        while i < items.count {
            let it = items[i]
            if ArtifactRows.isArtifact(it) {
                let group = ArtifactRows.group(in: items, from: i)
                out.append(.artifacts(group))
                i += group.count
                continue
            }
            if it.kind.type == "subagent" {
                var group: [TurnItem] = []
                while i < items.count, items[i].kind.type == "subagent", items[i].runId == it.runId {
                    group.append(items[i]); i += 1
                }
                out.append(.agents(runId: it.runId, items: group))
                continue
            }
            if (standalone.contains(it.kind.type) || it.isMcpCard || it.isFreshSessionDivider) {
                if it.kind.type != "thread_created" { out.append(.item(it)) }
                if it.kind.type == "user_message", runStart[it.runId] == nil { runStart[it.runId] = it.createdAtMs }
                i += 1
                continue
            }
            // Séquence d'un même run jusqu'au prochain élément autonome.
            var run: [TurnItem] = []
            let rid = it.runId
            while i < items.count, items[i].runId == rid, items[i].kind.type != "subagent", !(standalone.contains(items[i].kind.type) || items[i].isMcpCard || items[i].isFreshSessionDivider) {
                run.append(items[i])
                i += 1
            }
            let finalIdx = run.lastIndex(where: { $0.kind.type == "assistant_message" })
            let isRunning = TimelinePlanRows.stillRuns(rid, workingRunId: workingRunId, next: i, count: items.count, runningWork: runningWork)
            var work = run
            var final: TurnItem?
            if let f = finalIdx, !isRunning {
                final = run[f]
                work.remove(at: f)
            }
            // The plan stays visible after the fold (its latest state); simple mode hides the running fold until the answer.
            let parts = TimelinePlanRows.split(work, running: isRunning, runningWork: runningWork, justEnded: final != nil && rid == endedRunId)
            work = parts.work
            if !work.isEmpty || parts.keepsPlace && i >= items.count {
                let itemsStart = run.map(\.createdAtMs).min() ?? 0
                // Only the run's first fold counts from the user message; later folds keep their own span.
                let start = min(runStart.removeValue(forKey: rid) ?? itemsStart, itemsStart)
                let end = run.map(\.updatedAtMs).max() ?? start
                let cp = work.first(where: { $0.kind.type == "checkpoint" })
                let dur = max(end - start, Int64(cp?.kind.durationMs ?? 0))
                out.append(.work(runId: rid, items: work, durationMs: dur, running: isRunning))
            }
            if let p = parts.plan { out.append(.item(p)) }
            if let l = parts.live { out.append(.item(l)) }
            if let f = final { out.append(.item(f)) }
        }
        return out
    }
}

/// [chat-ui] Chiffres du pli "Worked for" : commandes, fichiers touchés, lignes ajoutées et retirées, échecs.
struct WorkedForStats: Equatable {
    var commands = 0
    var failed = 0
    var files = 0
    var added = 0
    var removed = 0
    var tools = 0

    init(_ items: [TurnItem]) {
        var paths = Set<String>()
        for it in items {
            switch it.kind.type {
            case "command_execution":
                commands += 1
                if let c = it.kind.exitCode, c != 0 { failed += 1 }
            case "file_change":
                paths.insert(it.kind.path ?? it.id)
                added += Int(it.kind.added ?? 0)
                removed += Int(it.kind.removed ?? 0)
            case "dynamic_tool", "mcp_tool_call", "web_search", "file_search":
                tools += 1
            default: break
            }
        }
        files = paths.count
    }
}

struct WorkedForSummary: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let stats: WorkedForStats

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { counts }
                    VStack(alignment: .leading, spacing: 4) { counts }
                }
            } else {
                HStack(spacing: 8) { counts }
            }
        }
        .labelStyle(WorkedForLabelStyle())
        .textFont(12, weight: .regular).monospacedDigit()
        .foregroundStyle(FStyle.textDim(scheme))
    }

    @ViewBuilder private var counts: some View {
        if stats.commands > 0 {
            Label { Text("\(stats.commands)") } icon: { Image(systemName: "terminal") }
                .accessibilityLabel("\(stats.commands) \(stats.commands == 1 ? "command" : "commands")")
        }
        if stats.tools > 0 {
            Label { Text("\(stats.tools)") } icon: { Image(systemName: "wrench.and.screwdriver") }
                .accessibilityLabel("\(stats.tools) \(stats.tools == 1 ? "tool" : "tools")")
        }
        if stats.files > 0 {
            HStack(spacing: 4) {
                Image(systemName: "doc")
                Text("\(stats.files)")
                if stats.added > 0 { Text("+\(stats.added)").foregroundStyle(FondationPalette.doneGreen.opacity(0.9)) }
                if stats.removed > 0 { Text("\u{2212}\(stats.removed)").foregroundStyle(FondationPalette.diffRed.opacity(0.9)) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(stats.files) \(stats.files == 1 ? "file" : "files"), \(stats.added) added, \(stats.removed) removed")
        }
        if stats.failed > 0 {
            Label { Text("\(stats.failed)") } icon: { Image(systemName: "xmark.circle") }
                .foregroundStyle(FondationPalette.diffRed.opacity(0.85))
                .accessibilityLabel("\(stats.failed) failed")
        }
    }
}

private struct WorkedForLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon.textFont(10.5); configuration.title }
    }
}

struct WorkedForRow: View {
    /// The header is 28 pt high and is touched over 44 pt: the rest is the empty space above the row, so it takes
    /// nothing from the message before it nor from the links of the answer under it.
    static let touchLead: CGFloat = 18
    static func hint(expanded: Bool, count: Int) -> String {
        let noun = count == 1 ? "tool call" : "tool calls"
        return "Double tap to \(expanded ? "hide" : "show") \(count) \(noun)."
    }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.mobileBotChrome) private var botChrome
    @Environment(\.timelineStore) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let items: [TurnItem]
    let durationMs: Int64
    let running: Bool
    let render: (TurnItem) -> AnyView
    /// [threads-B] Run fold chip ("N agents", ThreadFeed agentsLabel), at the end of the header row.
    var trailing: AnyView? = nil
    /// Open or closed, kept outside the row so a rebuild while the turn streams keeps it (issue #7).
    @State private var folds = WorkFoldExpansion.shared
    private var expanded: Bool {
        withLiveLine ? folds.isActivityOpen(runId: items.first?.runId) : folds.isExpanded(items, running: running)
    }
    private func toggle() {
        if withLiveLine { return folds.setActivityOpen(!expanded, runId: items.first?.runId) }
        let waiting = store?.currentPage?.thread.runState.waitingRunId
        folds.set(!expanded, items, waiting: waiting != nil && waiting == items.first?.runId && FActivity.usesActivityRow(mode))
    }
    @UIModeSetting private var mode

    /// Simple mode: "Ran 3 commands, edited 2 files" (FondationKit); nil otherwise.
    private var simpleSentence: String? {
        if withLiveLine { return TimelineWorkLabels.soFar(TimelineWorkStats(items)) }
        guard mode == .simple, !running else { return nil }
        let s = TimelineWorkStats(items).sentence
        return s.isEmpty ? nil : s
    }

    /// "Worked for Xs". No time while the turn runs: the live line under the chat has the timer (#23).
    @ViewBuilder private var workedLabel: some View {
        if botChrome != nil || running {
            // [bots] A bot's thread shows no time: "Working" then "Worked".
            Text(running ? "Working" : "Worked")
                .textFont(13)
                .foregroundStyle(FStyle.textMuted(scheme))
        } else {
            // Calm timeline: system font at 13 pt in every theme, never monospaced, digits kept steady.
            Text(TimelineWorkLabels.worked(running: false, duration: FStyle.duration(durationMs)))
                .textFont(13)
                .monospacedDigit()
                .foregroundStyle(FStyle.textMuted(scheme))
        }
    }

    /// Simple mode, the turn runs: the working row under the thread opens and closes the same steps (issue #7).
    /// The header is there from the first word of the answer, so nothing moves at the end (issue #23).
    private var withLiveLine: Bool { running && FActivity.usesActivityRow(mode) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The agents go under the header at the accessibility text sizes: no word of either is cut (#21).
            TextStack(spacing: 0) {
                Button {
                    withAnimation(MobileMotion.snappy) { toggle() }
                } label: {
                    HStack(spacing: 6) {
                        if let sentence = simpleSentence {
                            // Simple mode: one plain sentence, "Ran 3 commands, edited 2 files" (same as the Mac).
                            Text(sentence)
                                .textFont(13)
                                .foregroundStyle(FStyle.textMuted(scheme))
                                .layoutPriority(1)
                        } else if typeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 4) {
                                workedLabel
                                WorkedForSummary(stats: .init(items))
                            }
                        } else {
                        workedLabel
                            .layoutPriority(1)
                        // [chat-ui] Résumé compact du pli (Claude Code / Codex) : commandes, fichiers, +/-, échecs.
                        WorkedForSummary(stats: .init(items))
                        }
                        Image(systemName: "chevron.right")
                            .glyphFont(10, weight: .semibold)
                            .foregroundStyle(FStyle.textDim(scheme))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .textLines(1)
                    .fixedSize(horizontal: false, vertical: typeSize.isAccessibilitySize)
                    .padding(.vertical, 6)
                    // Toute la largeur de la ligne ouvre le pli (zone exposée à l'accessibilité, fil UIKit compris).
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, Self.touchLead)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, -Self.touchLead)
                // [ios-threads] Thread-work-log.tsx group header hint.
                .accessibilityHint(Self.hint(expanded: expanded, count: items.count))
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if let trailing { trailing.frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 220, alignment: typeSize.isAccessibilitySize ? .leading : .trailing) }
            }
            // No step yet: only the place of the header.
            .opacity(items.isEmpty ? 0 : 1)
            .allowsHitTesting(!items.isEmpty)
            .accessibilityHidden(items.isEmpty)

            // Collapsed while running, the fold shows nothing more: the inline Working row under the
            // thread already names the current step (issue #9), and the steps show once it is opened.
            if expanded {
                // [chat-ui] Contenu déplié sous un filet vertical discret (plus de trait plein sous chaque pli).
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { render($0) }
                }
                .environment(\.timelineLiveStepId, running && items.last?.kind.type == "reasoning" ? items.last?.id : nil)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(FStyle.divider(scheme)).frame(width: 1)
                }
                .padding(.top, 4)
                .padding(.bottom, 4)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Tool calls")
            }
        }
    }
}

// MARK: - Icônes lucide (tracés SVG d'origine)

/// Analyseur minimal de chemins SVG (M L H V C S Q T A Z, absolus et relatifs).
enum SVGPathParser {
    static func parse(_ d: String) -> Path {
        var p = Path()
        let chars = Array(d.utf8)
        var i = 0
        var cmd: UInt8 = 0
        var cur = CGPoint.zero, start = CGPoint.zero, lastCtrl: CGPoint?
        func skip() { while i < chars.count, chars[i] == 32 || chars[i] == 44 || chars[i] == 10 || chars[i] == 9 { i += 1 } }
        func isCmd(_ c: UInt8) -> Bool { (c >= 65 && c <= 90 || c >= 97 && c <= 122) && c != 101 && c != 69 }
        func num() -> CGFloat {
            skip()
            let s = i
            if i < chars.count, chars[i] == 45 || chars[i] == 43 { i += 1 }
            var dot = false
            while i < chars.count {
                let c = chars[i]
                if c >= 48 && c <= 57 { i += 1 }
                else if c == 46 && !dot { dot = true; i += 1 }
                else if (c == 101 || c == 69) { i += 1; if i < chars.count, chars[i] == 45 || chars[i] == 43 { i += 1 } }
                else { break }
            }
            return CGFloat(Double(String(decoding: chars[s..<i], as: UTF8.self)) ?? 0)
        }
        func flag() -> Bool { skip(); let c = chars[i]; i += 1; return c == 49 }
        while true {
            skip()
            if i >= chars.count { break }
            if isCmd(chars[i]) { cmd = chars[i]; i += 1 }
            let rel = cmd >= 97
            let o = rel ? cur : .zero
            switch cmd | 0x20 {
            case 109: // m
                cur = CGPoint(x: o.x + num(), y: o.y + num()); start = cur; p.move(to: cur)
                cmd = rel ? 108 : 76; lastCtrl = nil
            case 108: cur = CGPoint(x: o.x + num(), y: o.y + num()); p.addLine(to: cur); lastCtrl = nil
            case 104: cur = CGPoint(x: (rel ? cur.x : 0) + num(), y: cur.y); p.addLine(to: cur); lastCtrl = nil
            case 118: cur = CGPoint(x: cur.x, y: (rel ? cur.y : 0) + num()); p.addLine(to: cur); lastCtrl = nil
            case 99:
                let c1 = CGPoint(x: o.x + num(), y: o.y + num()), c2 = CGPoint(x: o.x + num(), y: o.y + num())
                cur = CGPoint(x: o.x + num(), y: o.y + num()); p.addCurve(to: cur, control1: c1, control2: c2); lastCtrl = c2
            case 115:
                let c1 = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let c2 = CGPoint(x: o.x + num(), y: o.y + num())
                cur = CGPoint(x: o.x + num(), y: o.y + num()); p.addCurve(to: cur, control1: c1, control2: c2); lastCtrl = c2
            case 113:
                let c = CGPoint(x: o.x + num(), y: o.y + num())
                cur = CGPoint(x: o.x + num(), y: o.y + num()); p.addQuadCurve(to: cur, control: c); lastCtrl = c
            case 116:
                let c = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                cur = CGPoint(x: o.x + num(), y: o.y + num()); p.addQuadCurve(to: cur, control: c); lastCtrl = c
            case 97:
                let rx = num(), ry = num(), rot = num(), large = flag(), sweep = flag()
                let end = CGPoint(x: o.x + num(), y: o.y + num())
                arc(&p, from: cur, to: end, rx: rx, ry: ry, rot: rot, large: large, sweep: sweep)
                cur = end; lastCtrl = nil
            case 122: p.closeSubpath(); cur = start; lastCtrl = nil
            default: i += 1
            }
        }
        return p
    }

    /// Arc elliptique SVG converti en courbes de Bézier cubiques.
    private static func arc(_ p: inout Path, from a: CGPoint, to b: CGPoint, rx rx0: CGFloat, ry ry0: CGFloat, rot: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(rx0), ry = abs(ry0)
        if rx == 0 || ry == 0 || a == b { p.addLine(to: b); return }
        let phi = rot * .pi / 180, cs = cos(phi), sn = sin(phi)
        let dx = (a.x - b.x) / 2, dy = (a.y - b.y) / 2
        let x1 = cs * dx + sn * dy, y1 = -sn * dx + cs * dy
        let lam = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lam > 1 { rx *= sqrt(lam); ry *= sqrt(lam) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var co = sqrt(max(0, num / den))
        if large == sweep { co = -co }
        let cxp = co * rx * y1 / ry, cyp = -co * ry * x1 / rx
        let cx = cs * cxp - sn * cyp + (a.x + b.x) / 2, cy = sn * cxp + cs * cyp + (a.y + b.y) / 2
        func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let s: CGFloat = ux * vy - uy * vx < 0 ? -1 : 1
            let d = (ux * vx + uy * vy) / (hypot(ux, uy) * hypot(vx, vy))
            return s * acos(max(-1, min(1, d)))
        }
        let t1 = ang(1, 0, (x1 - cxp) / rx, (y1 - cyp) / ry)
        var dt = ang((x1 - cxp) / rx, (y1 - cyp) / ry, (-x1 - cxp) / rx, (-y1 - cyp) / ry)
        if !sweep && dt > 0 { dt -= 2 * .pi } else if sweep && dt < 0 { dt += 2 * .pi }
        let segs = Int(ceil(abs(dt) / (.pi / 2)))
        let delta = dt / CGFloat(segs)
        let k = 4 / 3 * tan(delta / 4)
        var t = t1
        for _ in 0..<segs {
            let c1 = cos(t), s1 = sin(t), c2 = cos(t + delta), s2 = sin(t + delta)
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: cx + rx * x * cs - ry * y * sn, y: cy + rx * x * sn + ry * y * cs) }
            p.addCurve(to: pt(c2, s2), control1: pt(c1 - k * s1, s1 + k * c1), control2: pt(c2 + k * s2, s2 - k * c2))
            t += delta
        }
    }
}

/// Icônes (lucide + logos), dessinées depuis leurs tracés SVG.
enum FIconName: String {
    case search, folder, newThread, settings, pullRequests, issues, usage, providerUpdate
    case maximize, panelBottom, panelRight, panelList, sidebarLeft
    case attach, mic, submit, more, branch, shieldOff, laptop, chevronDown, chevronUp, chevronRight, plus
    case cloudUpload, fileDiff, arrowRight, refresh, rowsStacked, columnsSplit, wrap, pilcrow, check
    case star, zap, ultracode, claude, x, grip, terminal, globe, gitCommit, gitPullRequest, link
    case openai, lock, pencilLine, shieldCheck, folderGit, bot
    case earth, squareTerminal, files, link2, smartphone, messages
}

struct FIconDef {
    var vb: CGFloat = 24
    var origin: CGFloat = 0
    var stroke: CGFloat? = 2
    let d: [String]
}

enum FIcons {
    static func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) -> String {
        "M\(cx - r) \(cy)a\(r) \(r) 0 1 0 \(2 * r) 0a\(r) \(r) 0 1 0 \(-2 * r) 0Z"
    }
    static func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> String {
        "M\(x + r) \(y)H\(x + w - r)a\(r) \(r) 0 0 1 \(r) \(r)V\(y + h - r)a\(r) \(r) 0 0 1 \(-r) \(r)H\(x + r)a\(r) \(r) 0 0 1 \(-r) \(-r)V\(y + r)a\(r) \(r) 0 0 1 \(r) \(-r)Z"
    }

    static let defs: [FIconName: FIconDef] = [
        .search: FIconDef(d: ["m21 21-4.34-4.34", circle(11, 11, 8)]),
        .folder: FIconDef(d: ["M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"]),
        .newThread: FIconDef(d: ["M12 3H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7", "M18.375 2.625a1 1 0 0 1 3 3l-9.013 9.014a2 2 0 0 1-.853.505l-2.873.84a.5.5 0 0 1-.62-.62l.84-2.873a2 2 0 0 1 .506-.852z"]),
        .settings: FIconDef(d: ["M9.671 4.136a2.34 2.34 0 0 1 4.659 0 2.34 2.34 0 0 0 3.319 1.915 2.34 2.34 0 0 1 2.33 4.033 2.34 2.34 0 0 0 0 3.831 2.34 2.34 0 0 1-2.33 4.033 2.34 2.34 0 0 0-3.319 1.915 2.34 2.34 0 0 1-4.659 0 2.34 2.34 0 0 0-3.32-1.915 2.34 2.34 0 0 1-2.33-4.033 2.34 2.34 0 0 0 0-3.831A2.34 2.34 0 0 1 6.35 6.051a2.34 2.34 0 0 0 3.319-1.915", circle(12, 12, 3)]),
        .pullRequests: FIconDef(d: [circle(5, 6, 3), "M5 9v12", circle(19, 18, 3), "m15 9-3-3 3-3", "M12 6h5a2 2 0 0 1 2 2v7"]),
        .issues: FIconDef(d: [circle(12, 12, 10), circle(12, 12, 1)]),
        .usage: FIconDef(d: ["M5 21v-6", "M12 21V3", "M19 21V9"]),
        .providerUpdate: FIconDef(d: [circle(12, 12, 10), "m16 12-4-4-4 4", "M12 16V8"]),
        .maximize: FIconDef(d: ["M15 3h6v6", "m21 3-7 7", "m3 21 7-7", "M9 21H3v-6"]),
        .panelBottom: FIconDef(d: [rect(3, 3, 18, 18, 2), "M3 15h18"]),
        .panelRight: FIconDef(d: [rect(3, 3, 18, 18, 2), "M15 3v18"]),
        .panelList: FIconDef(d: [rect(3, 3, 18, 18, 2), "M7 8h10", "M7 12h10", "M7 16h10"]),
        .sidebarLeft: FIconDef(d: [rect(3, 3, 18, 18, 2), "M9 3v18", "m16 15-3-3 3-3"]),
        .attach: FIconDef(d: ["m16 6-8.414 8.586a2 2 0 0 0 2.829 2.829l8.414-8.586a4 4 0 1 0-5.657-5.657l-8.379 8.551a6 6 0 1 0 8.485 8.485l8.379-8.551"]),
        .mic: FIconDef(d: ["M12 19v3", "M19 10v2a7 7 0 0 1-14 0v-2", rect(9, 2, 6, 13, 3)]),
        .submit: FIconDef(vb: 14, stroke: 1.8, d: ["M7 11.5V2.5M7 2.5L3 6.5M7 2.5L11 6.5"]),
        .more: FIconDef(d: [circle(12, 12, 1), circle(19, 12, 1), circle(5, 12, 1)]),
        .branch: FIconDef(d: ["M15 6a9 9 0 0 0-9 9V3", circle(18, 6, 3), circle(6, 18, 3)]),
        .shieldOff: FIconDef(d: ["m2 2 20 20", "M5 5a1 1 0 0 0-1 1v7c0 5 3.5 7.5 7.67 8.94a1 1 0 0 0 .67.01c2.35-.82 4.48-1.97 5.9-3.71", "M9.309 3.652A12.252 12.252 0 0 0 11.24 2.28a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1v7a9.784 9.784 0 0 1-.08 1.264"]),
        .laptop: FIconDef(d: ["M18 5a2 2 0 0 1 2 2v8.526a2 2 0 0 0 .212.897l1.068 2.127a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45l1.068-2.127A2 2 0 0 0 4 15.526V7a2 2 0 0 1 2-2z", "M20.054 15.987H3.946"]),
        .chevronDown: FIconDef(d: ["m6 9 6 6 6-6"]),
        .chevronUp: FIconDef(d: ["m18 15-6-6-6 6"]),
        .chevronRight: FIconDef(d: ["m9 18 6-6-6-6"]),
        .plus: FIconDef(d: ["M5 12h14", "M12 5v14"]),
        .cloudUpload: FIconDef(d: ["M12 13v8", "M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242", "m8 17 4-4 4 4"]),
        .fileDiff: FIconDef(d: ["M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z", "M9 10h6", "M12 13V7", "M9 17h6"]),
        .arrowRight: FIconDef(d: ["M5 12h14", "m12 5 7 7-7 7"]),
        .refresh: FIconDef(d: ["M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8", "M21 3v5h-5", "M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16", "M8 16H3v5"]),
        .rowsStacked: FIconDef(d: [rect(3, 3, 18, 18, 2), "M21 9H3", "M21 15H3"]),
        .columnsSplit: FIconDef(d: [rect(3, 3, 18, 18, 2), "M12 3v18"]),
        .wrap: FIconDef(d: ["m16 16-3 3 3 3", "M3 12h14.5a1 1 0 0 1 0 7H13", "M3 19h6", "M3 5h18"]),
        .pilcrow: FIconDef(d: ["M13 4v16", "M17 4v16", "M19 4H9.5a4.5 4.5 0 0 0 0 9H13"]),
        .check: FIconDef(d: ["M20 6 9 17l-5-5"]),
        .star: FIconDef(d: ["M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.123 2.123 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.123 2.123 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.122 2.122 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.122 2.122 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.122 2.122 0 0 0 1.597-1.16z"]),
        .zap: FIconDef(d: ["M4 14a1 1 0 0 1-.78-1.63l9.9-10.2a.5.5 0 0 1 .86.46l-1.92 6.02A1 1 0 0 0 13 10h7a1 1 0 0 1 .78 1.63l-9.9 10.2a.5.5 0 0 1-.86-.46l1.92-6.02A1 1 0 0 0 11 14z"]),
        .x: FIconDef(d: ["M18 6 6 18", "m6 6 12 12"]),
        .grip: FIconDef(d: [circle(9, 12, 1), circle(9, 5, 1), circle(9, 19, 1), circle(15, 12, 1), circle(15, 5, 1), circle(15, 19, 1)]),
        .terminal: FIconDef(d: ["M12 19h8", "m4 17 6-6-6-6"]),
        .globe: FIconDef(d: [circle(12, 12, 10), "M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20", "M2 12h20"]),
        .gitCommit: FIconDef(d: [circle(12, 12, 3), "M3 12h6", "M15 12h6"]),
        .gitPullRequest: FIconDef(d: [circle(18, 18, 3), circle(6, 6, 3), "M13 6h3a2 2 0 0 1 2 2v7", "M6 9v12"]),
        .link: FIconDef(d: ["M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71", "M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"]),
        .ultracode: FIconDef(d: [rect(3, 3, 8, 8, 2), "M7 11v4a2 2 0 0 0 2 2h4", rect(13, 13, 8, 8, 2)]),
        .earth: FIconDef(d: ["M21.54 15H17a2 2 0 0 0-2 2v4.54", "M7 3.34V5a3 3 0 0 0 3 3a2 2 0 0 1 2 2c0 1.1.9 2 2 2a2 2 0 0 0 2-2c0-1.1.9-2 2-2h3.17", "M11 21.95V18a2 2 0 0 0-2-2a2 2 0 0 1-2-2v-1a2 2 0 0 0-2-2H2.05", circle(12, 12, 10)]),
        .squareTerminal: FIconDef(d: ["m7 11 2-2-2-2", "M11 13h4", rect(3, 3, 18, 18, 2)]),
        .files: FIconDef(d: ["M15 2h-4a2 2 0 0 0-2 2v11a2 2 0 0 0 2 2h8a2 2 0 0 0 2-2V8", "M16.706 2.706A2.4 2.4 0 0 0 15 2v5a1 1 0 0 0 1 1h5a2.4 2.4 0 0 0-.706-1.706z", "M5 7a2 2 0 0 0-2 2v11a2 2 0 0 0 2 2h8a2 2 0 0 0 1.732-1"]),
        .link2: FIconDef(d: ["M9 17H7A5 5 0 0 1 7 7h2", "M15 7h2a5 5 0 1 1 0 10h-2", "M8 12h8"]),
        .smartphone: FIconDef(d: [rect(5, 2, 14, 20, 2), "M12 18h.01"]),
        .messages: FIconDef(d: ["M16 10a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 14.286V4a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2z", "M20 9a2 2 0 0 1 2 2v10.286a.71.71 0 0 1-1.212.502l-2.202-2.202A2 2 0 0 0 17.172 19H10a2 2 0 0 1-2-2v-1"]),
        .bot: FIconDef(d: ["M12 8V4H8", rect(4, 8, 16, 12, 2), "M2 14h2", "M20 14h2", "M15 13v2", "M9 13v2"]),
        .lock: FIconDef(d: [rect(3, 11, 18, 11, 2), "M7 11V7a5 5 0 0 1 10 0v4"]),
        .pencilLine: FIconDef(d: ["M13 21h8", "M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z"]),
        .shieldCheck: FIconDef(d: ["M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z", "m9 12 2 2 4-4"]),
        .folderGit: FIconDef(d: ["M18 19a5 5 0 0 1-5-5v8", "M9 20H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69.9l.81 1.2a2 2 0 0 0 1.67.9H20a2 2 0 0 1 2 2v5", circle(13, 12, 2), circle(20, 19, 2)]),
        .openai: FIconDef(vb: 411, origin: 100, stroke: nil, d: ["M252.794 108.802C289.191 99.0484 326.265 110.305 351.148 135.135C385.113 126.072 422.85 134.862 449.492 161.505C476.136 188.149 484.925 225.888 475.862 259.85V259.854C500.696 284.735 511.95 321.81 502.198 358.207C492.447 394.602 464.161 421.084 430.215 430.217C421.083 464.162 394.603 492.448 358.206 502.199C321.812 511.951 284.734 500.693 259.852 475.864C225.887 484.927 188.15 476.137 161.507 449.495C134.864 422.851 126.073 385.111 135.136 351.149C110.304 326.266 99.0496 289.192 108.801 252.795C118.552 216.4 146.84 189.918 180.784 180.785C189.917 146.841 216.396 118.553 252.794 108.802ZM374.292 407.145C374.292 411.271 372.092 415.086 368.517 417.148L283.723 466.102C302.487 480.585 327.555 486.459 352.217 479.852C386.997 470.532 410.068 439.312 410.555 405.006V317.717C410.555 315.08 409.125 312.621 406.843 311.303L374.292 292.509V407.145ZM251.868 415.897C248.296 417.959 243.893 417.959 240.317 415.897L155.526 366.942C152.366 390.436 159.811 415.08 177.866 433.136H177.863C203.325 458.594 241.896 462.962 271.85 446.232L347.449 402.586C349.735 401.268 351.148 398.8 351.148 396.163V358.579L251.868 415.897ZM368.602 220.628C366.319 219.309 363.474 219.318 361.191 220.637L328.641 239.431L427.921 296.749C431.496 298.811 433.697 302.627 433.697 306.752V404.661C455.622 395.654 473.244 376.881 479.851 352.218C489.169 317.442 473.668 281.85 444.201 264.274L368.602 220.628ZM177.303 206.34C155.377 215.348 137.756 234.122 131.148 258.783C121.832 293.561 137.331 329.153 166.799 346.727L242.398 390.373C244.68 391.692 247.525 391.684 249.807 390.366L282.357 371.572L183.078 314.253C179.504 312.189 177.303 308.375 177.303 304.251V206.34ZM259.849 279.145V331.858L305.5 358.213L351.15 331.858V279.145L305.5 252.789L259.849 279.145ZM327.276 144.9C308.512 130.418 283.445 124.543 258.782 131.15C224.002 140.471 200.931 171.691 200.445 205.995V293.286C200.445 295.923 201.875 298.381 204.158 299.7L236.707 318.493V203.856C236.707 199.731 238.909 195.916 242.483 193.853L327.276 144.9ZM433.137 177.867C407.675 152.407 369.103 148.038 339.149 164.769L263.55 208.415C261.265 209.734 259.852 212.202 259.852 214.838V252.423L359.132 195.105C362.703 193.041 367.108 193.041 370.682 195.105L455.473 244.06C458.635 220.567 451.189 195.922 433.135 177.867H433.137Z"]),
        .claude: FIconDef(vb: 256, stroke: nil, d: ["m50.228 170.321 50.357-28.257.843-2.463-.843-1.361h-2.462l-8.426-.518-28.775-.778-24.952-1.037-24.175-1.296-6.092-1.297L0 125.796l.583-3.759 5.12-3.434 7.324.648 16.202 1.101 24.304 1.685 17.629 1.037 26.118 2.722h4.148l.583-1.685-1.426-1.037-1.101-1.037-25.147-17.045-27.22-18.017-14.258-10.37-7.713-5.25-3.888-4.925-1.685-10.758 7-7.713 9.397.649 2.398.648 9.527 7.323 20.35 15.75L94.817 91.9l3.889 3.24 1.555-1.102.195-.777-1.75-2.917-14.453-26.118-15.425-26.572-6.87-11.018-1.814-6.61c-.648-2.723-1.102-4.991-1.102-7.778l7.972-10.823L71.42 0 82.05 1.426l4.472 3.888 6.61 15.101 10.694 23.786 16.591 32.34 4.861 9.592 2.592 8.879.973 2.722h1.685v-1.556l1.36-18.211 2.528-22.36 2.463-28.776.843-8.1 4.018-9.722 7.971-5.25 6.222 2.981 5.12 7.324-.713 4.73-3.046 19.768-5.962 30.98-3.889 20.739h2.268l2.593-2.593 10.499-13.934 17.628-22.036 7.778-8.749 9.073-9.657 5.833-4.601h11.018l8.1 12.055-3.628 12.443-11.342 14.388-9.398 12.184-13.48 18.147-8.426 14.518.778 1.166 2.01-.194 30.46-6.481 16.462-2.982 19.637-3.37 8.88 4.148.971 4.213-3.5 8.62-20.998 5.184-24.628 4.926-36.682 8.685-.454.324.519.648 16.526 1.555 7.065.389h17.304l32.21 2.398 8.426 5.574 5.055 6.805-.843 5.184-12.962 6.611-17.498-4.148-40.83-9.721-14-3.5h-1.944v1.167l11.666 11.406 21.387 19.314 26.767 24.887 1.36 6.157-3.434 4.86-3.63-.518-23.526-17.693-9.073-7.972-20.545-17.304h-1.36v1.814l4.73 6.935 25.017 37.59 1.296 11.536-1.814 3.76-6.481 2.268-7.13-1.297-14.647-20.544-15.1-23.138-12.185-20.739-1.49.843-7.194 77.448-3.37 3.953-7.778 2.981-6.48-4.925-3.436-7.972 3.435-15.749 4.148-20.544 3.37-16.333 3.046-20.285 1.815-6.74-.13-.454-1.49.194-15.295 20.999-23.267 31.433-18.406 19.702-4.407 1.75-7.648-3.954.713-7.064 4.277-6.286 25.47-32.405 15.36-20.092 9.917-11.6-.065-1.686h-.583L44.07 198.125l-12.055 1.555-5.185-4.86.648-7.972 2.463-2.593 20.35-13.999-.064.065Z"]),
    ]

    nonisolated(unsafe) private static var cache: [FIconName: Path] = [:]
    static func path(_ name: FIconName) -> Path {
        if let p = cache[name] { return p }
        var p = Path()
        for d in defs[name]?.d ?? [] { p.addPath(SVGPathParser.parse(d)) }
        cache[name] = p
        return p
    }
}

/// Icône à la taille CSS voulue (16 px par défaut, trait lucide de 2 px sur 24).
struct FIcon: View {
    let name: FIconName
    var size: CGFloat = 16
    var color: Color?
    var strokeScale: CGFloat = 1
    /// Tracé lucide rempli (`fill-current`), ex. l'étoile des favoris.
    var filled = false

    var body: some View {
        let def = FIcons.defs[name] ?? FIconDef(d: [])
        let s = size / def.vb
        let p = FIcons.path(name).applying(CGAffineTransform(translationX: -def.origin, y: -def.origin).concatenating(CGAffineTransform(scaleX: s, y: s)))
        Group {
            if filled {
                p.fill(color ?? .primary, style: FillStyle(eoFill: false))
                    .overlay(p.stroke(color ?? .primary, style: StrokeStyle(lineWidth: (def.stroke ?? 0) * s, lineCap: .round, lineJoin: .round)))
            } else if let w = def.stroke {
                p.stroke(color ?? .primary, style: StrokeStyle(lineWidth: w * s * strokeScale, lineCap: .round, lineJoin: .round))
            } else {
                p.fill(color ?? FStyle.hex(0xD97757), style: FillStyle(eoFill: true))
            }
        }
        .frame(width: size, height: size)
    }
}

