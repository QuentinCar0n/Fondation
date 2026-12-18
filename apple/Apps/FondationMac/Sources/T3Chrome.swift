import AppKit
import FondationKit
import SwiftUI

struct ProjectBadge: View {
    let name: String
    /// Icône choisie dans « Choose project icon » (rangée par nom, voir ProjectIconChoice).
    @AppStorage private var icon: String
    init(name: String) {
        self.name = name
        _icon = AppStorage(wrappedValue: "", ProjectIconChoice.byNameKey(name))
    }
    var body: some View {
        if let c = ProjectIconChoice(icon) {
            ProjectIconGlyph(name: name, size: 18, choice: c)
        } else {
            monogram
        }
    }
    /// Icône du projet (détectée par le démon) ou icône générée depuis le nom.
    private var monogram: some View {
        ProjectIconView(name: name, size: 18)
    }
}

/// Icône T3 : petit bouton carré, fond gris uniquement quand actif.
struct ChromeIcon: View {
    @Environment(\.colorScheme) private var scheme
    let symbol: String
    var active = false
    var size: CGFloat = 14
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(active ? T3.textStrong(scheme) : T3.textMuted(scheme))
                .frame(width: 28, height: 28)
                .background(active ? T3.pill(scheme) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Glyphes de panneau dessinés au trait, comme les icônes lucide de T3 (PanelBottom, PanelRight, liste).
enum PanelGlyphKind { case bottom, right, envList }

struct PanelGlyph: Shape {
    let kind: PanelGlyphKind
    func path(in r: CGRect) -> Path {
        var p = Path(roundedRect: r.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 2.5)
        switch kind {
        case .bottom:
            let y = r.maxY - r.height * 0.32
            p.move(to: CGPoint(x: r.minX + 0.75, y: y)); p.addLine(to: CGPoint(x: r.maxX - 0.75, y: y))
        case .right:
            let x = r.maxX - r.width * 0.36
            p.move(to: CGPoint(x: x, y: r.minY + 0.75)); p.addLine(to: CGPoint(x: x, y: r.maxY - 0.75))
        case .envList:
            for f in [0.32, 0.5, 0.68] {
                let y = r.minY + r.height * f
                p.move(to: CGPoint(x: r.minX + r.width * 0.26, y: y)); p.addLine(to: CGPoint(x: r.maxX - r.width * 0.26, y: y))
            }
        }
        return p
    }
}

struct GlyphIcon: View {
    @Environment(\.colorScheme) private var scheme
    let kind: PanelGlyphKind
    var active = false
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            PanelGlyph(kind: kind)
                .stroke(active ? T3.textStrong(scheme) : T3.textMuted(scheme), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                .frame(width: 14, height: 14)
                .frame(width: 28, height: 28)
                .background(active ? T3.pill(scheme) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
    }

    private var helpText: String {
        switch kind {
        case .bottom: return "Toggle terminal drawer (⌘J)"
        case .right: return "Toggle right panel (⌘⌥B)"
        case .envList: return "Toggle thread details panel (⌘⇧B)"
        }
    }
}

struct SpinningDots: View {
    @State private var angle = 0.0
    var color: Color
    var body: some View {
        Image(systemName: "circle.dotted")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .rotationEffect(.degrees(angle))
            .onAppear {
                withAnimation(.linear(duration: 2.4).repeatForever(autoreverses: false)) { angle = 360 }
            }
    }
}

/// Statut d'un thread dans la sidebar, à la T3 : "Working", "Done", "Waiting", ou l'âge.
struct ThreadStatusLabel: View {
    @Environment(\.colorScheme) private var scheme
    let thread: ThreadSummary

    var body: some View {
        Group {
            if thread.pendingApprovals > 0 || thread.runState.isAwaitingInput {
                HStack(spacing: 4) {
                    Image(systemName: "circle.dashed").font(.system(size: 11))
                    Text("Waiting")
                }
                .foregroundStyle(T3.textMuted(scheme))
            } else if thread.runState.isWorking {
                HStack(spacing: 4) {
                    SpinningDots(color: T3.working)
                    Text("Working")
                }
                .foregroundStyle(T3.working)
            } else if thread.runState.kind == "completed" && Int64(Date().timeIntervalSince1970 * 1000) - thread.updatedAtMs < 120_000 {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle").font(.system(size: 11))
                    Text("Done")
                }
                .foregroundStyle(T3.done)
            } else {
                Text(T3.relative(thread.updatedAtMs))
                    .foregroundStyle(T3.textMuted(scheme))
            }
        }
        .font(.system(size: 12.5))
    }
}

/// Configure la fenêtre comme T3 : barre de titre transparente de 52 pt, feux centrés verticalement.
struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.styleMask.insert(.fullSizeContentView)
            // Pas de NSToolbar : sa vue couvre la bande de 52 pt et avalait les clics de l'en-tête
            // (titre du thread, fil d'Ariane, "+"). Les feux sont placés à la main, centrés comme T3.
            w.toolbar = nil
            TrafficLights.install(on: w)
            w.isMovableByWindowBackground = false
            let env = ProcessInfo.processInfo.environment
            if let ws = env["FONDATION_W"], let hs = env["FONDATION_H"], let wd = Double(ws), let hd = Double(hs) {
                w.setContentSize(NSSize(width: wd, height: hd))
                w.center()
            }
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Feux de la fenêtre centrés dans la barre de titre de 52 pt (centre du bouton fermer à 26, 26), sans toolbar.
@MainActor
enum TrafficLights {
    static let band: CGFloat = 52
    static let firstCenterX: CGFloat = 26
    private static var observers: [ObjectIdentifier: [NSObjectProtocol]] = [:]
    private static var appearanceObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]

    static func install(on w: NSWindow) {
        layout(w)
        let id = ObjectIdentifier(w)
        guard observers[id] == nil else { return }
        let names: [Notification.Name] = [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                                          NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification]
        var list = names.map { n in
            NotificationCenter.default.addObserver(forName: n, object: w, queue: .main) { [weak w] _ in
                MainActor.assumeIsolated { if let w { layout(w) } }
            }
        }
        // AppKit relays out the title bar at 28 pt on its own (appearance switch when the daemon's
        // theme differs from the system one at launch, title change...): the lights then jumped to
        // the top-left corner. Put them back after AppKit's pass whenever the container moves.
        if let container = w.standardWindowButton(.closeButton)?.superview?.superview {
            container.postsFrameChangedNotifications = true
            list.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: container, queue: .main) { [weak w] _ in
                MainActor.assumeIsolated { if let w { relayoutSoon(w) } }
            })
        }
        observers[id] = list
        appearanceObservers[id] = w.observe(\.effectiveAppearance, options: [.new]) { [weak w] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let w { relayoutSoon(w) } } }
        }
    }

    /// Re-applies the layout after AppKit's own title bar layout pass has finished.
    private static func relayoutSoon(_ w: NSWindow) {
        DispatchQueue.main.async { MainActor.assumeIsolated { layout(w) } }
    }

    static func layout(_ w: NSWindow) {
        guard !w.styleMask.contains(.fullScreen),
              let close = w.standardWindowButton(.closeButton),
              let mini = w.standardWindowButton(.miniaturizeButton),
              let zoom = w.standardWindowButton(.zoomButton),
              let container = close.superview?.superview else { return }
        // Agrandit le conteneur de la barre de titre à 52 pt, collé en haut de la fenêtre.
        var cf = container.frame
        cf.size.height = band
        cf.origin.y = w.frame.height - band
        container.frame = cf
        let buttons = [close, mini, zoom]
        let spacing = mini.frame.minX - close.frame.minX
        guard let host = close.superview else { return }
        let h = close.frame.height
        // Coordonnées du bouton dans son parent (non retourné : y part du bas).
        let topInHost = host.convert(NSPoint(x: 0, y: w.frame.height), from: nil).y
        for (i, b) in buttons.enumerated() {
            var f = b.frame
            f.origin.x = firstCenterX - f.width / 2 + CGFloat(i) * spacing
            let yFromTop = band / 2 - h / 2
            f.origin.y = host.isFlipped ? yFromTop : topInHost - yFromTop - h
            b.setFrameOrigin(f.origin)
        }
    }
}

/// Regroupe la timeline comme T3 : message utilisateur, puis "Worked for Xs" repliable, puis la réponse finale.
enum TimelineBlock: Identifiable {
    case item(TurnItem)
    case work(runId: String, items: [TurnItem], durationMs: Int64, running: Bool)

    var id: String {
        switch self {
        case .item(let i): return i.id
        case .work(let r, let items, _, _): return "work_\(r)_\(items.first?.id ?? "")"
        }
    }

    static func build(_ items: [TurnItem], workingRunId: String?, hideRunning: Bool = false) -> [TimelineBlock] {
        // Identical failures in a row show once, with a count (TimelineFailureStreaks, FondationKit).
        let items = TimelinePlanRows.latestPerRun(TimelineFailureStreaks.visible(items)) // one checklist per turn
        var out: [TimelineBlock] = []
        var i = 0
        // Run start = the user message that opened it: Claude may send its whole reply at once,
        // so the run's own items can span only a few ms ("Worked for 368ms" after 30 s of work).
        var runStart: [String: Int64] = [:]
        let standalone: Set<String> = [
            "user_message", "approval_request", "user_input_request", "secret_request",
            // EXTRA Fondation: browser intervention card (captcha, password, 2FA), its own row.
            "browser_intervention",
            "proposed_plan", "error", "context_compaction", "html_visual", "thread_created",
            // Cartes de demande et lignes de cycle de vie T3, hors du pli "Worked for".
            "feedback_request", "handoff_request", "link_request", "compaction", "fork", "run_interrupt_result",
            // T3 `thread_created` (lifecycle row) and `workflowOpening` (opening block).
            "created_thread", "workflow_opening",
            // T3 HandoffRow "Context handoff" and modelSwitch note, their own rows.
            "handoff",
        ]
        while i < items.count {
            let it = items[i]
            if (standalone.contains(it.kind.type) || it.isMcpCard) {
                if it.kind.type != "thread_created" { out.append(.item(it)) }
                if it.kind.type == "user_message", runStart[it.runId] == nil { runStart[it.runId] = it.createdAtMs }
                i += 1
                continue
            }
            // Séquence d'un même run jusqu'au prochain élément autonome.
            var run: [TurnItem] = []
            let rid = it.runId
            while i < items.count, items[i].runId == rid, !(standalone.contains(items[i].kind.type) || items[i].isMcpCard) {
                run.append(items[i])
                i += 1
            }
            let finalIdx = run.lastIndex(where: { $0.kind.type == "assistant_message" })
            let isRunning = workingRunId == rid
            var work = run
            var final: TurnItem?
            if let f = finalIdx, !isRunning {
                final = run[f]
                work.remove(at: f)
            }
            let parts = TimelinePlanRows.split(work, running: isRunning, hideRunning: hideRunning); work = parts.work // plan kept visible
            if !work.isEmpty {
                let itemsStart = run.map(\.createdAtMs).min() ?? 0
                // Only the run's first fold counts from the user message; later folds keep their own span.
                let start = min(runStart.removeValue(forKey: rid) ?? itemsStart, itemsStart)
                let end = run.map(\.updatedAtMs).max() ?? start
                let cp = work.first(where: { $0.kind.type == "checkpoint" })
                let dur = max(end - start, Int64(cp?.kind.durationMs ?? 0))
                out.append(.work(runId: rid, items: work, durationMs: dur, running: isRunning))
            }
            out += [parts.plan, parts.live, final].compactMap { $0 }.map(TimelineBlock.item)
        }
        return out
    }
}

struct WorkedForRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineContext) private var context
    @UIModeSetting private var mode
    let items: [TurnItem]
    let durationMs: Int64
    let running: Bool
    let render: (TurnItem) -> AnyView
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.28)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    let stats = TimelineWorkStats(items); let simple = mode == .simple && !running && !stats.sentence.isEmpty
                    Text(simple ? stats.sentence : context.isBotThread ? (running ? "Working" : "Worked")
                         : TimelineWorkLabels.worked(running: running, duration: T3.duration(durationMs)))
                        .font(simple ? .system(size: 13) : T3.theme == .codex ? TimelineWorkLabels.statusFont(13) : T3.body)
                        .foregroundStyle(T3.textMuted(scheme)).layoutPriority(1) // [bots] no time on a bot's thread
                    if !simple { TimelineWorkSummary(stats: stats) } // icon summary (Claude Code, Codex), as on iPhone
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(T3.textDim(scheme))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .lineLimit(1)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if !expanded, running, let last = items.last {
                // Replié par défaut pendant le run : seule la dernière commande en cours, qui glisse à chaque nouvelle.
                ZStack(alignment: .leading) {
                    render(last)
                        .id(last.id)
                        .transition(.asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(T3.divider(scheme)).frame(width: 1)
                }
                .padding(.vertical, 4)
                .animation(.spring(response: 0.38, dampingFraction: 0.86), value: last.id)
            }
            if expanded {
                // T3 : la liste dépliée du groupe porte l'aria-label "Tool calls".
                // Contenu sous un filet vertical discret plutôt qu'un trait plein sous chaque pli (même idiome qu'iOS).
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items) { render($0) }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(T3.divider(scheme)).frame(width: 1)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Tool calls")
            }
        }
    }
}

// MARK: - Icônes lucide de T3 (tracés SVG d'origine)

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

/// Icônes de T3 Code (lucide + logos), dessinées depuis leurs tracés SVG.
enum T3IconName: String {
    case search, folder, newThread, settings, pullRequests, issues, usage, providerUpdate
    case maximize, panelBottom, panelRight, panelList, sidebarLeft
    case attach, mic, submit, more, branch, shieldOff, laptop, chevronDown, chevronUp, chevronRight, plus
    case cloudUpload, fileDiff, arrowRight, refresh, rowsStacked, columnsSplit, wrap, pilcrow, check
    case star, zap, ultracode, claude, x, grip, terminal, globe, gitCommit, gitPullRequest, link
    case openai, lock, pencilLine, shieldCheck, folderGit, bot
    case earth, squareTerminal, files, link2, smartphone, messages
}

struct T3IconDef {
    var vb: CGFloat = 24
    var origin: CGFloat = 0
    var stroke: CGFloat? = 2
    let d: [String]
}

enum T3Icons {
    static func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) -> String {
        "M\(cx - r) \(cy)a\(r) \(r) 0 1 0 \(2 * r) 0a\(r) \(r) 0 1 0 \(-2 * r) 0Z"
    }
    static func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> String {
        "M\(x + r) \(y)H\(x + w - r)a\(r) \(r) 0 0 1 \(r) \(r)V\(y + h - r)a\(r) \(r) 0 0 1 \(-r) \(r)H\(x + r)a\(r) \(r) 0 0 1 \(-r) \(-r)V\(y + r)a\(r) \(r) 0 0 1 \(r) \(-r)Z"
    }

    static let defs: [T3IconName: T3IconDef] = [
        .search: T3IconDef(d: ["m21 21-4.34-4.34", circle(11, 11, 8)]),
        .folder: T3IconDef(d: ["M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"]),
        .newThread: T3IconDef(d: ["M12 3H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7", "M18.375 2.625a1 1 0 0 1 3 3l-9.013 9.014a2 2 0 0 1-.853.505l-2.873.84a.5.5 0 0 1-.62-.62l.84-2.873a2 2 0 0 1 .506-.852z"]),
        .settings: T3IconDef(d: ["M9.671 4.136a2.34 2.34 0 0 1 4.659 0 2.34 2.34 0 0 0 3.319 1.915 2.34 2.34 0 0 1 2.33 4.033 2.34 2.34 0 0 0 0 3.831 2.34 2.34 0 0 1-2.33 4.033 2.34 2.34 0 0 0-3.319 1.915 2.34 2.34 0 0 1-4.659 0 2.34 2.34 0 0 0-3.32-1.915 2.34 2.34 0 0 1-2.33-4.033 2.34 2.34 0 0 0 0-3.831A2.34 2.34 0 0 1 6.35 6.051a2.34 2.34 0 0 0 3.319-1.915", circle(12, 12, 3)]),
        .pullRequests: T3IconDef(d: [circle(5, 6, 3), "M5 9v12", circle(19, 18, 3), "m15 9-3-3 3-3", "M12 6h5a2 2 0 0 1 2 2v7"]),
        .issues: T3IconDef(d: [circle(12, 12, 10), circle(12, 12, 1)]),
        .usage: T3IconDef(d: ["M5 21v-6", "M12 21V3", "M19 21V9"]),
        .providerUpdate: T3IconDef(d: [circle(12, 12, 10), "m16 12-4-4-4 4", "M12 16V8"]),
        .maximize: T3IconDef(d: ["M15 3h6v6", "m21 3-7 7", "m3 21 7-7", "M9 21H3v-6"]),
        .panelBottom: T3IconDef(d: [rect(3, 3, 18, 18, 2), "M3 15h18"]),
        .panelRight: T3IconDef(d: [rect(3, 3, 18, 18, 2), "M15 3v18"]),
        .panelList: T3IconDef(d: [rect(3, 3, 18, 18, 2), "M7 8h10", "M7 12h10", "M7 16h10"]),
        .sidebarLeft: T3IconDef(d: [rect(3, 3, 18, 18, 2), "M9 3v18", "m16 15-3-3 3-3"]),
        .attach: T3IconDef(d: ["m16 6-8.414 8.586a2 2 0 0 0 2.829 2.829l8.414-8.586a4 4 0 1 0-5.657-5.657l-8.379 8.551a6 6 0 1 0 8.485 8.485l8.379-8.551"]),
        .mic: T3IconDef(d: ["M12 19v3", "M19 10v2a7 7 0 0 1-14 0v-2", rect(9, 2, 6, 13, 3)]),
        .submit: T3IconDef(vb: 14, stroke: 1.8, d: ["M7 11.5V2.5M7 2.5L3 6.5M7 2.5L11 6.5"]),
        .more: T3IconDef(d: [circle(12, 12, 1), circle(19, 12, 1), circle(5, 12, 1)]),
        .branch: T3IconDef(d: ["M15 6a9 9 0 0 0-9 9V3", circle(18, 6, 3), circle(6, 18, 3)]),
        .shieldOff: T3IconDef(d: ["m2 2 20 20", "M5 5a1 1 0 0 0-1 1v7c0 5 3.5 7.5 7.67 8.94a1 1 0 0 0 .67.01c2.35-.82 4.48-1.97 5.9-3.71", "M9.309 3.652A12.252 12.252 0 0 0 11.24 2.28a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1v7a9.784 9.784 0 0 1-.08 1.264"]),
        .laptop: T3IconDef(d: ["M18 5a2 2 0 0 1 2 2v8.526a2 2 0 0 0 .212.897l1.068 2.127a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45l1.068-2.127A2 2 0 0 0 4 15.526V7a2 2 0 0 1 2-2z", "M20.054 15.987H3.946"]),
        .chevronDown: T3IconDef(d: ["m6 9 6 6 6-6"]),
        .chevronUp: T3IconDef(d: ["m18 15-6-6-6 6"]),
        .chevronRight: T3IconDef(d: ["m9 18 6-6-6-6"]),
        .plus: T3IconDef(d: ["M5 12h14", "M12 5v14"]),
        .cloudUpload: T3IconDef(d: ["M12 13v8", "M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242", "m8 17 4-4 4 4"]),
        .fileDiff: T3IconDef(d: ["M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z", "M9 10h6", "M12 13V7", "M9 17h6"]),
        .arrowRight: T3IconDef(d: ["M5 12h14", "m12 5 7 7-7 7"]),
        .refresh: T3IconDef(d: ["M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8", "M21 3v5h-5", "M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16", "M8 16H3v5"]),
        .rowsStacked: T3IconDef(d: [rect(3, 3, 18, 18, 2), "M21 9H3", "M21 15H3"]),
        .columnsSplit: T3IconDef(d: [rect(3, 3, 18, 18, 2), "M12 3v18"]),
        .wrap: T3IconDef(d: ["m16 16-3 3 3 3", "M3 12h14.5a1 1 0 0 1 0 7H13", "M3 19h6", "M3 5h18"]),
        .pilcrow: T3IconDef(d: ["M13 4v16", "M17 4v16", "M19 4H9.5a4.5 4.5 0 0 0 0 9H13"]),
        .check: T3IconDef(d: ["M20 6 9 17l-5-5"]),
        .star: T3IconDef(d: ["M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.123 2.123 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.123 2.123 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.122 2.122 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.122 2.122 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.122 2.122 0 0 0 1.597-1.16z"]),
        .zap: T3IconDef(d: ["M4 14a1 1 0 0 1-.78-1.63l9.9-10.2a.5.5 0 0 1 .86.46l-1.92 6.02A1 1 0 0 0 13 10h7a1 1 0 0 1 .78 1.63l-9.9 10.2a.5.5 0 0 1-.86-.46l1.92-6.02A1 1 0 0 0 11 14z"]),
        .x: T3IconDef(d: ["M18 6 6 18", "m6 6 12 12"]),
        .grip: T3IconDef(d: [circle(9, 12, 1), circle(9, 5, 1), circle(9, 19, 1), circle(15, 12, 1), circle(15, 5, 1), circle(15, 19, 1)]),
        .terminal: T3IconDef(d: ["M12 19h8", "m4 17 6-6-6-6"]),
        .globe: T3IconDef(d: [circle(12, 12, 10), "M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20", "M2 12h20"]),
        .gitCommit: T3IconDef(d: [circle(12, 12, 3), "M3 12h6", "M15 12h6"]),
        .gitPullRequest: T3IconDef(d: [circle(18, 18, 3), circle(6, 6, 3), "M13 6h3a2 2 0 0 1 2 2v7", "M6 9v12"]),
        .link: T3IconDef(d: ["M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71", "M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"]),
        .ultracode: T3IconDef(d: [rect(3, 3, 8, 8, 2), "M7 11v4a2 2 0 0 0 2 2h4", rect(13, 13, 8, 8, 2)]),
        .earth: T3IconDef(d: ["M21.54 15H17a2 2 0 0 0-2 2v4.54", "M7 3.34V5a3 3 0 0 0 3 3a2 2 0 0 1 2 2c0 1.1.9 2 2 2a2 2 0 0 0 2-2c0-1.1.9-2 2-2h3.17", "M11 21.95V18a2 2 0 0 0-2-2a2 2 0 0 1-2-2v-1a2 2 0 0 0-2-2H2.05", circle(12, 12, 10)]),
        .squareTerminal: T3IconDef(d: ["m7 11 2-2-2-2", "M11 13h4", rect(3, 3, 18, 18, 2)]),
        .files: T3IconDef(d: ["M15 2h-4a2 2 0 0 0-2 2v11a2 2 0 0 0 2 2h8a2 2 0 0 0 2-2V8", "M16.706 2.706A2.4 2.4 0 0 0 15 2v5a1 1 0 0 0 1 1h5a2.4 2.4 0 0 0-.706-1.706z", "M5 7a2 2 0 0 0-2 2v11a2 2 0 0 0 2 2h8a2 2 0 0 0 1.732-1"]),
        .link2: T3IconDef(d: ["M9 17H7A5 5 0 0 1 7 7h2", "M15 7h2a5 5 0 1 1 0 10h-2", "M8 12h8"]),
        .smartphone: T3IconDef(d: [rect(5, 2, 14, 20, 2), "M12 18h.01"]),
        .messages: T3IconDef(d: ["M16 10a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 14.286V4a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2z", "M20 9a2 2 0 0 1 2 2v10.286a.71.71 0 0 1-1.212.502l-2.202-2.202A2 2 0 0 0 17.172 19H10a2 2 0 0 1-2-2v-1"]),
        .bot: T3IconDef(d: ["M12 8V4H8", rect(4, 8, 16, 12, 2), "M2 14h2", "M20 14h2", "M15 13v2", "M9 13v2"]),
        .lock: T3IconDef(d: [rect(3, 11, 18, 11, 2), "M7 11V7a5 5 0 0 1 10 0v4"]),
        .pencilLine: T3IconDef(d: ["M13 21h8", "M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z"]),
        .shieldCheck: T3IconDef(d: ["M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z", "m9 12 2 2 4-4"]),
        .folderGit: T3IconDef(d: ["M18 19a5 5 0 0 1-5-5v8", "M9 20H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69.9l.81 1.2a2 2 0 0 0 1.67.9H20a2 2 0 0 1 2 2v5", circle(13, 12, 2), circle(20, 19, 2)]),
        .openai: T3IconDef(vb: 411, origin: 100, stroke: nil, d: ["M252.794 108.802C289.191 99.0484 326.265 110.305 351.148 135.135C385.113 126.072 422.85 134.862 449.492 161.505C476.136 188.149 484.925 225.888 475.862 259.85V259.854C500.696 284.735 511.95 321.81 502.198 358.207C492.447 394.602 464.161 421.084 430.215 430.217C421.083 464.162 394.603 492.448 358.206 502.199C321.812 511.951 284.734 500.693 259.852 475.864C225.887 484.927 188.15 476.137 161.507 449.495C134.864 422.851 126.073 385.111 135.136 351.149C110.304 326.266 99.0496 289.192 108.801 252.795C118.552 216.4 146.84 189.918 180.784 180.785C189.917 146.841 216.396 118.553 252.794 108.802ZM374.292 407.145C374.292 411.271 372.092 415.086 368.517 417.148L283.723 466.102C302.487 480.585 327.555 486.459 352.217 479.852C386.997 470.532 410.068 439.312 410.555 405.006V317.717C410.555 315.08 409.125 312.621 406.843 311.303L374.292 292.509V407.145ZM251.868 415.897C248.296 417.959 243.893 417.959 240.317 415.897L155.526 366.942C152.366 390.436 159.811 415.08 177.866 433.136H177.863C203.325 458.594 241.896 462.962 271.85 446.232L347.449 402.586C349.735 401.268 351.148 398.8 351.148 396.163V358.579L251.868 415.897ZM368.602 220.628C366.319 219.309 363.474 219.318 361.191 220.637L328.641 239.431L427.921 296.749C431.496 298.811 433.697 302.627 433.697 306.752V404.661C455.622 395.654 473.244 376.881 479.851 352.218C489.169 317.442 473.668 281.85 444.201 264.274L368.602 220.628ZM177.303 206.34C155.377 215.348 137.756 234.122 131.148 258.783C121.832 293.561 137.331 329.153 166.799 346.727L242.398 390.373C244.68 391.692 247.525 391.684 249.807 390.366L282.357 371.572L183.078 314.253C179.504 312.189 177.303 308.375 177.303 304.251V206.34ZM259.849 279.145V331.858L305.5 358.213L351.15 331.858V279.145L305.5 252.789L259.849 279.145ZM327.276 144.9C308.512 130.418 283.445 124.543 258.782 131.15C224.002 140.471 200.931 171.691 200.445 205.995V293.286C200.445 295.923 201.875 298.381 204.158 299.7L236.707 318.493V203.856C236.707 199.731 238.909 195.916 242.483 193.853L327.276 144.9ZM433.137 177.867C407.675 152.407 369.103 148.038 339.149 164.769L263.55 208.415C261.265 209.734 259.852 212.202 259.852 214.838V252.423L359.132 195.105C362.703 193.041 367.108 193.041 370.682 195.105L455.473 244.06C458.635 220.567 451.189 195.922 433.135 177.867H433.137Z"]),
        .claude: T3IconDef(vb: 256, stroke: nil, d: ["m50.228 170.321 50.357-28.257.843-2.463-.843-1.361h-2.462l-8.426-.518-28.775-.778-24.952-1.037-24.175-1.296-6.092-1.297L0 125.796l.583-3.759 5.12-3.434 7.324.648 16.202 1.101 24.304 1.685 17.629 1.037 26.118 2.722h4.148l.583-1.685-1.426-1.037-1.101-1.037-25.147-17.045-27.22-18.017-14.258-10.37-7.713-5.25-3.888-4.925-1.685-10.758 7-7.713 9.397.649 2.398.648 9.527 7.323 20.35 15.75L94.817 91.9l3.889 3.24 1.555-1.102.195-.777-1.75-2.917-14.453-26.118-15.425-26.572-6.87-11.018-1.814-6.61c-.648-2.723-1.102-4.991-1.102-7.778l7.972-10.823L71.42 0 82.05 1.426l4.472 3.888 6.61 15.101 10.694 23.786 16.591 32.34 4.861 9.592 2.592 8.879.973 2.722h1.685v-1.556l1.36-18.211 2.528-22.36 2.463-28.776.843-8.1 4.018-9.722 7.971-5.25 6.222 2.981 5.12 7.324-.713 4.73-3.046 19.768-5.962 30.98-3.889 20.739h2.268l2.593-2.593 10.499-13.934 17.628-22.036 7.778-8.749 9.073-9.657 5.833-4.601h11.018l8.1 12.055-3.628 12.443-11.342 14.388-9.398 12.184-13.48 18.147-8.426 14.518.778 1.166 2.01-.194 30.46-6.481 16.462-2.982 19.637-3.37 8.88 4.148.971 4.213-3.5 8.62-20.998 5.184-24.628 4.926-36.682 8.685-.454.324.519.648 16.526 1.555 7.065.389h17.304l32.21 2.398 8.426 5.574 5.055 6.805-.843 5.184-12.962 6.611-17.498-4.148-40.83-9.721-14-3.5h-1.944v1.167l11.666 11.406 21.387 19.314 26.767 24.887 1.36 6.157-3.434 4.86-3.63-.518-23.526-17.693-9.073-7.972-20.545-17.304h-1.36v1.814l4.73 6.935 25.017 37.59 1.296 11.536-1.814 3.76-6.481 2.268-7.13-1.297-14.647-20.544-15.1-23.138-12.185-20.739-1.49.843-7.194 77.448-3.37 3.953-7.778 2.981-6.48-4.925-3.436-7.972 3.435-15.749 4.148-20.544 3.37-16.333 3.046-20.285 1.815-6.74-.13-.454-1.49.194-15.295 20.999-23.267 31.433-18.406 19.702-4.407 1.75-7.648-3.954.713-7.064 4.277-6.286 25.47-32.405 15.36-20.092 9.917-11.6-.065-1.686h-.583L44.07 198.125l-12.055 1.555-5.185-4.86.648-7.972 2.463-2.593 20.35-13.999-.064.065Z"]),
    ]

    nonisolated(unsafe) private static var cache: [T3IconName: Path] = [:]
    static func path(_ name: T3IconName) -> Path {
        if let p = cache[name] { return p }
        var p = Path()
        for d in defs[name]?.d ?? [] { p.addPath(SVGPathParser.parse(d)) }
        cache[name] = p
        return p
    }
}

/// Icône T3 à la taille CSS voulue (16 px par défaut, trait lucide de 2 px sur 24).
struct T3Icon: View {
    let name: T3IconName
    var size: CGFloat = 16
    var color: Color?
    var strokeScale: CGFloat = 1
    /// Tracé lucide rempli (`fill-current`), ex. l'étoile des favoris.
    var filled = false

    var body: some View {
        let def = T3Icons.defs[name] ?? T3IconDef(d: [])
        let s = size / def.vb
        let p = T3Icons.path(name).applying(CGAffineTransform(translationX: -def.origin, y: -def.origin).concatenating(CGAffineTransform(scaleX: s, y: s)))
        Group {
            if filled {
                p.fill(color ?? .primary, style: FillStyle(eoFill: false))
                    .overlay(p.stroke(color ?? .primary, style: StrokeStyle(lineWidth: (def.stroke ?? 0) * s, lineCap: .round, lineJoin: .round)))
            } else if let w = def.stroke {
                p.stroke(color ?? .primary, style: StrokeStyle(lineWidth: w * s * strokeScale, lineCap: .round, lineJoin: .round))
            } else {
                p.fill(color ?? T3.hex(0xD97757), style: FillStyle(eoFill: true))
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Popovers T3 (dans la fenêtre, sans flèche)

/// Placement d'un popover T3 par rapport à son bouton.
enum T3PopoverPlacement {
    case aboveTrailing, aboveLeading, belowTrailing, belowLeading
}

struct T3PopoverItem: Identifiable {
    let id: String
    let anchor: Anchor<CGRect>
    let placement: T3PopoverPlacement
    let gap: CGFloat
    let dx: CGFloat
    let content: AnyView
    let dismiss: () -> Void
}

struct T3PopoverKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: [T3PopoverItem] = []
    static func reduce(value: inout [T3PopoverItem], nextValue: () -> [T3PopoverItem]) { value += nextValue() }
}

/// Fond, bord et ombre des popovers T3 : `bg-popover/84` flouté, bord blanc 10 %, rayon 8.
struct T3PopoverChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = 8
    func body(content: Content) -> some View {
        content
            .background(scheme == .dark ? T3.surfaceDark : T3.hex(0xFFFFFF))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(T3.hairline(scheme), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 14, y: 14)
    }
}

extension View {
    func t3PopoverChrome(radius: CGFloat = 8) -> some View { modifier(T3PopoverChrome(radius: radius)) }

    /// Popover T3 dessiné dans la fenêtre (comme le web) : pas de flèche, aligné sur le bouton.
    func t3Popover<C: View>(
        isPresented: Binding<Bool>,
        id: String = UUID().uuidString,
        placement: T3PopoverPlacement = .aboveTrailing,
        gap: CGFloat = 4,
        dx: CGFloat = 0,
        @ViewBuilder content: @escaping () -> C
    ) -> some View {
        anchorPreference(key: T3PopoverKey.self, value: .bounds) { a in
            guard isPresented.wrappedValue else { return [] }
            return [T3PopoverItem(id: id, anchor: a, placement: placement, gap: gap, dx: dx,
                                  content: AnyView(content()), dismiss: { isPresented.wrappedValue = false })]
        }
    }

    /// À poser une fois sur la vue racine de la fenêtre.
    func t3PopoverHost() -> some View {
        overlayPreferenceValue(T3PopoverKey.self) { items in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    if !items.isEmpty {
                        Color.black.opacity(0.001)
                            .contentShape(Rectangle())
                            .onTapGesture { items.forEach { $0.dismiss() } }
                        Button("") { items.forEach { $0.dismiss() } }
                            .keyboardShortcut(.cancelAction)
                            .opacity(0)
                            .frame(width: 0, height: 0)
                    }
                    ForEach(items) { item in
                        let r = geo[item.anchor]
                        let (pt, align): (CGPoint, Alignment) = {
                            switch item.placement {
                            case .aboveTrailing: return (CGPoint(x: r.maxX + item.dx, y: r.minY - item.gap), .bottomTrailing)
                            case .aboveLeading: return (CGPoint(x: r.minX + item.dx, y: r.minY - item.gap), .bottomLeading)
                            case .belowTrailing: return (CGPoint(x: r.maxX + item.dx, y: r.maxY + item.gap), .topTrailing)
                            case .belowLeading: return (CGPoint(x: r.minX + item.dx, y: r.maxY + item.gap), .topLeading)
                            }
                        }()
                        Color.clear
                            .frame(width: 0, height: 0)
                            .overlay(alignment: align) { item.content.fixedSize() }
                            .position(pt)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
        }
    }
}

/// Bouton de ligne T3 : fond blanc 6 % au survol, coins de 8.
struct T3RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { T3RowButtonBody(configuration: configuration) }
}

private struct T3RowButtonBody: View {
    @Environment(\.colorScheme) private var scheme
    let configuration: ButtonStyle.Configuration
    @State private var hover = false
    var body: some View {
        configuration.label
            .background(hover || configuration.isPressed ? T3.fg(scheme).opacity(0.06) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hover = $0 }
    }
}

/// Menu déroulant T3 (Choose editor, Git action options) : marge 4, lignes de 28.
struct T3MenuList<Content: View>: View {
    var width: CGFloat?
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(4)
            .frame(width: width.map { $0 - 2 }, alignment: .leading)
            .padding(1)
            .t3PopoverChrome()
    }
}

struct T3MenuListRow<Icon: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var shortcut: String?
    var enabled = true
    @ViewBuilder let icon: () -> Icon
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                icon().frame(width: 16, height: 16)
                Text(title).font(.system(size: 14)).foregroundStyle(enabled ? T3.fg(scheme) : T3.fgMuted(scheme))
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fgMuted(scheme))
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(hover && enabled ? T3.fg(scheme).opacity(0.08) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hover = $0 }
    }
}

/// Logo VS Code de T3 (trois facettes bleues découpées par le masque d'origine).
struct VSCodeLogo: View {
    private static let mask = SVGPathParser.parse("M70.912 99.317a6.223 6.223 0 0 0 4.96-.19l20.589-9.907A6.25 6.25 0 0 0 100 83.587V16.413a6.25 6.25 0 0 0-3.54-5.632L75.874.874a6.226 6.226 0 0 0-7.104 1.21L29.355 38.04 12.187 25.01a4.162 4.162 0 0 0-5.318.236l-5.506 5.009a4.168 4.168 0 0 0-.004 6.162L16.247 50 1.36 63.583a4.168 4.168 0 0 0 .004 6.162l5.506 5.01a4.162 4.162 0 0 0 5.318.236l17.168-13.032L68.77 97.917a6.217 6.217 0 0 0 2.143 1.4ZM75.015 27.3 45.11 50l29.906 22.701V27.3Z")
    private static let parts: [(String, UInt32)] = [
        ("M96.461 10.796 75.857.876a6.23 6.23 0 0 0-7.107 1.207l-67.451 61.5a4.167 4.167 0 0 0 .004 6.162l5.51 5.009a4.167 4.167 0 0 0 5.32.236l81.228-61.62c2.725-2.067 6.639-.124 6.639 3.297v-.24a6.25 6.25 0 0 0-3.539-5.63Z", 0x0065A9),
        ("m96.461 89.204-20.604 9.92a6.229 6.229 0 0 1-7.107-1.207l-67.451-61.5a4.167 4.167 0 0 1 .004-6.162l5.51-5.009a4.167 4.167 0 0 1 5.32-.236l81.228 61.62c2.725 2.067 6.639.124 6.639-3.297v.24a6.25 6.25 0 0 1-3.539 5.63Z", 0x007ACC),
        ("M75.858 99.126a6.232 6.232 0 0 1-7.108-1.21c2.306 2.307 6.25.674 6.25-2.588V4.672c0-3.262-3.944-4.895-6.25-2.589a6.232 6.232 0 0 1 7.108-1.21l20.6 9.908A6.25 6.25 0 0 1 100 16.413v67.174a6.25 6.25 0 0 1-3.541 5.633l-20.601 9.906Z", 0x1F9CF0),
    ]
    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 100
            let t = CGAffineTransform(scaleX: s, y: s)
            ZStack {
                ForEach(0..<3, id: \.self) { i in
                    SVGPathParser.parse(Self.parts[i].0).applying(t).fill(T3.hex(Self.parts[i].1))
                }
            }
            .mask(Self.mask.applying(t).fill(style: FillStyle(eoFill: true)))
        }
    }
}

/// Logo Finder de T3.
struct FinderLogo: View {
    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 24
            let t = CGAffineTransform(scaleX: s, y: s)
            ZStack {
                SVGPathParser.parse(T3Icons.rect(2, 2, 20, 20, 4)).applying(t).fill(T3.hex(0x36A9F5))
                SVGPathParser.parse("M13 2h5a4 4 0 0 1 4 4v12a4 4 0 0 1-4 4h-6c-1-4-1-7 0-10H9c0-4 2-8 4-10Z").applying(t).fill(T3.hex(0xD9F1FF))
                SVGPathParser.parse("M7 7v2m10-2v2M6 15c3 3 9 3 12 0").applying(t)
                    .stroke(T3.hex(0x163A59), style: StrokeStyle(lineWidth: 1.5 * s, lineCap: .round))
            }
        }
    }
}

/// Bouton d'icône de l'en-tête T3 : 28 pt, icône lucide 16, fond blanc 4 % quand actif.
struct T3IconButton: View {
    @Environment(\.colorScheme) private var scheme
    let icon: T3IconName
    var active = false
    var size: CGFloat = 28
    var iconSize: CGFloat = 16
    var help: String = ""
    /// Couleur au repos (A1A1A1 par défaut ; pied de sidebar T3 : 8B8B8B).
    var restColor: Color? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            T3Icon(name: icon, size: iconSize, color: active || hover ? T3.fg(scheme) : (restColor ?? T3.fgMuted(scheme)))
                .frame(width: size, height: size)
                .background(active ? T3.fg(scheme).opacity(scheme == .dark ? 0.04 : 0.06) : (hover ? T3.fg(scheme).opacity(scheme == .dark ? 0.06 : 0.07) : .clear))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Badge projet T3 du fil d'Ariane : 14 pt, monogramme 8,25 gras, fond teinté 14 %, coins 25 %.
struct T3ProjectBadge: View {
    let name: String
    var size: CGFloat = 14
    @AppStorage private var icon: String
    init(name: String, size: CGFloat = 14) {
        self.name = name
        self.size = size
        _icon = AppStorage(wrappedValue: "", ProjectIconChoice.byNameKey(name))
    }
    var body: some View {
        if let c = ProjectIconChoice(icon) {
            ProjectIconGlyph(name: name, size: size, choice: c)
        } else {
            monogram
        }
    }
    /// Icône du projet (détectée par le démon) ou icône générée depuis le nom.
    private var monogram: some View {
        ProjectIconView(name: name, size: size)
    }
}

// ── Sidebar T3 : état client, appels serveur directs, dialogues ──

/// État local de la sidebar (T3 garde aussi ces préférences côté client) :
/// portée projet, projets épinglés, ordre des threads épinglés, recherches récentes,
/// notifications "Woke" ignorées, multi-sélection, annulation. Les archives vivent sur le démon.
@MainActor
@Observable
final class SidebarState {
    private let d = UserDefaults.standard
    /// "all", "none" (sans projet) ou un identifiant de projet.
    var scope: String { didSet { d.set(scope, forKey: "fondation.sidebar.scope") } }
    private(set) var pinnedProjects: [String]
    private(set) var recentSearches: [String]
    var selection: Set<String> = []
    var anchorId: String?
    var regenerating: Set<String> = []
    var undo: SidebarUndo?

    init() {
        scope = d.string(forKey: "fondation.sidebar.scope") ?? "all"
        pinnedProjects = d.stringArray(forKey: "fondation.sidebar.pinnedProjects") ?? []
        recentSearches = d.stringArray(forKey: "fondation.sidebar.recentSearches") ?? []
    }

    /// Les anciennes versions archivaient dans UserDefaults (`fondation.sidebar.archived`) : envoie
    /// chaque fil listé au démon une fois (`POST /api/threads/archive`), puis efface la liste.
    func migrateLegacyArchived(_ store: FondationStoreViewModel) async {
        let key = "fondation.sidebar.archived"
        guard let ids = d.stringArray(forKey: key), store.shell != nil else { return }
        if !ids.isEmpty {
            let r = await store.archiveThreads(ids)
            // Serveur trop ancien : garder la liste pour une prochaine tentative.
            if r.done.isEmpty && r.failures.values.contains(where: { $0.contains("does not support") }) { return }
        }
        d.removeObject(forKey: key)
    }

    /// "Auto-settle behavior › Never" lives on the daemon (`set_thread_auto_settle`, T3
    /// `thread.auto-settle.set`), as on iOS. Older builds kept it in this UserDefaults list: sends
    /// each listed thread to the daemon once, then deletes the list.
    func migrateLegacyAutoSettleOptOut(_ store: FondationStoreViewModel) async {
        let key = "fondation.sidebar.autoSettleOptOut"
        guard AutoSettleSettings.legacyMigrationAllowed, let ids = d.stringArray(forKey: key), store.shell != nil else { return }
        for id in ids {
            await store.setThreadAutoSettle(id, disabled: true)
        }
        d.removeObject(forKey: key)
    }

    func isProjectPinned(_ id: String) -> Bool { pinnedProjects.contains(id) }
    func toggleProjectPin(_ id: String) {
        if let i = pinnedProjects.firstIndex(of: id) { pinnedProjects.remove(at: i) } else { pinnedProjects.insert(id, at: 0) }
        d.set(pinnedProjects, forKey: "fondation.sidebar.pinnedProjects")
    }

    // Ordre manuel des sections Pinned et Active : tenu par le démon (`reorder_threads`, champs
    // `pin_order` / `active_order`), comme sur iOS, pour que les deux appareils montrent le même ordre.
    // Les anciennes listes locales (`fondation.sidebar.pinOrder` / `.activeOrder`) ne servent plus.
    func orderPinned(_ threads: [ThreadSummary]) -> [ThreadSummary] { ThreadListOrder.pinned(threads) }
    func orderActive(_ threads: [ThreadSummary]) -> [ThreadSummary] { ThreadListOrder.active(threads) }

    /// Déplace `id` juste avant `before` (nil = à la fin) dans les épinglés.
    func movePinned(_ id: String, before: String?, current: [String], store: FondationStoreViewModel) {
        let order = ThreadListOrder.moving(id, before: before, in: current)
        Task { await store.reorderThreads(section: "pinned", threadIds: order) }
    }
    func moveActive(_ id: String, before: String?, current: [String], store: FondationStoreViewModel) {
        let order = ThreadListOrder.moving(id, before: before, in: current)
        Task { await store.reorderThreads(section: "active", threadIds: order) }
    }

    func rememberSearch(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        recentSearches.removeAll { $0 == t }
        recentSearches.insert(t, at: 0)
        recentSearches = Array(recentSearches.prefix(8))
        d.set(recentSearches, forKey: "fondation.sidebar.recentSearches")
    }
    func clearSearchHistory() { recentSearches = []; d.set(recentSearches, forKey: "fondation.sidebar.recentSearches") }

    func notify(_ action: String, count: Int, undo: @escaping @MainActor () async -> Void) {
        let n = SidebarUndo(summary: count == 1 ? "\(action)," : "\(action) \(count),", run: undo, action: action, count: count)
        self.undo = n
        // T3 showThreadUndoNotice : la notice est annoncée à part (« Unpinned 2 threads, ⌘Z to undo »).
        SidebarUndo.announce("\(n.spoken), ⌘Z to undo")
        let id = n.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.undo?.id == id { self?.undo = nil }
        }
    }
}

struct SidebarUndo: Identifiable {
    let id = UUID()
    let summary: String
    let run: @MainActor () async -> Void
    var action = ""
    var count = 1

    private var noun: String { count == 1 ? "1 thread" : "\(count) threads" }
    /// T3 SUMMARY : « Archived 2 threads », « Unpinned 1 thread ».
    var spoken: String { "\(action) \(noun)" }
    /// T3 UNDONE : « Undid snooze of 2 threads », « Undid unpin of 1 thread ».
    var undone: String? {
        switch action {
        case "Settled": return "Undid settle of \(noun)"
        case "Snoozed": return "Undid snooze of \(noun)"
        case "Unpinned": return "Undid unpin of \(noun)"
        case "Archived": return "Undid archive of \(noun)"
        default: return nil
        }
    }

    @MainActor func announceUndone() { if let undone { Self.announce(undone) } }

    @MainActor static func announce(_ text: String) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

/// Commandes serveur que FondationKit n'expose pas encore (SnoozeThread, group_name, lecture d'un thread sans le sélectionner).
enum SidebarAPI {
    /// "Indefinitely" : réveil repoussé à l'an 9999 (le serveur traite `null` comme "pas de snooze").
    static let indefinitely = Date(timeIntervalSince1970: 253_402_300_000)
    /// Renvoie false si le daemon refuse la commande ou ne répond pas (toasts d'échec T3).
    @discardableResult
    static func dispatch(_ base: URL, _ command: [String: Any]) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["idempotency_key": "k_\(UUID().uuidString)", "command": command])
        LocalDaemonAuth.shared.authorize(&req) // the local daemon's API token (I11); nothing for another daemon
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req), let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
    @discardableResult
    static func snooze(_ base: URL, _ threadId: String, until: Date?) async -> Bool {
        await dispatch(base, ["type": "snooze_thread", "thread_id": threadId,
                              "snoozed_until_ms": until.map { Int64($0.timeIntervalSince1970 * 1000) } as Any])
    }
    @discardableResult
    static func pin(_ base: URL, _ threadId: String, _ pinned: Bool) async -> Bool {
        await dispatch(base, ["type": "update_thread", "thread_id": threadId, "title": NSNull(), "provider_instance_id": NSNull(),
                              "model_id": NSNull(), "runtime_mode": NSNull(), "interaction_mode": NSNull(), "pinned": pinned,
                              "group_name": NSNull()])
    }
    @discardableResult
    static func settle(_ base: URL, _ threadId: String, _ settled: Bool) async -> Bool {
        await dispatch(base, ["type": "settle_thread", "thread_id": threadId, "settled": settled])
    }
    /// `name` vide = retirer du groupe.
    static func setGroup(_ base: URL, _ threadId: String, _ name: String) async {
        await dispatch(base, ["type": "update_thread", "thread_id": threadId, "title": NSNull(), "provider_instance_id": NSNull(),
                              "model_id": NSNull(), "runtime_mode": NSNull(), "interaction_mode": NSNull(), "pinned": NSNull(),
                              "group_name": name])
    }
    static func page(_ base: URL, _ threadId: String) async -> TimelinePage? {
        guard let (data, _) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/threads/\(threadId)")) else { return nil }
        return try? JSONDecoder().decode(TimelinePage.self, from: data)
    }
    /// Titre court tiré du premier message (pas de route LLM côté serveur pour "Regenerate title").
    static func suggestedTitle(_ base: URL, _ threadId: String) async -> String? {
        guard let page = await page(base, threadId),
              let first = page.items.first(where: { $0.kind.type == "user_message" })?.kind.text else { return nil }
        let line = first.split(whereSeparator: \.isNewline).first.map(String.init) ?? first
        let words = line.split(separator: " ").prefix(7).joined(separator: " ")
        var t = String(words.prefix(60)).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !t.isEmpty else { return nil }
        t = t.prefix(1).uppercased() + t.dropFirst()
        return t
    }
    static func transcript(_ base: URL, _ threadId: String) async -> String {
        guard let page = await page(base, threadId) else { return "" }
        return page.items.compactMap { i -> String? in
            switch i.kind.type {
            case "user_message": return i.kind.text.map { "User: \($0)" }
            case "assistant_message", "agent_message": return (i.kind.text ?? i.kind.markdown).map { "Assistant: \($0)" }
            default: return nil
            }
        }.joined(separator: "\n\n")
    }
}

extension SnoozeOption {
    private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

    /// Décalage en jours d'un preset "at" (T3 : today 0, tomorrow 1, jour de semaine 1-7, jamais aujourd'hui).
    private func dayOffset(_ now: Date) -> Int {
        switch when {
        case "today": return 0
        case "tomorrow": return 1
        default:
            guard let idx = Self.weekdays.firstIndex(of: when) else { return 0 }
            let today = Calendar.current.component(.weekday, from: now) - 1
            let o = (idx - today + 7) % 7
            return o == 0 ? 7 : o
        }
    }

    private var minutes: Int { unit == "days" ? amount * 1440 : unit == "minutes" ? amount : amount * 60 }

    /// Réveil T3 (`cm`) : nil si l'heure du preset est déjà passée (le preset est alors masqué).
    func t3Target(from now: Date = Date()) -> Date? {
        if when == "indefinitely" { return nil }
        if when == "after" { return now.addingTimeInterval(Double(minutes) * 60) }
        let cal = Calendar.current
        let hm = time.split(separator: ":").compactMap { Int($0) }
        guard let day = cal.date(byAdding: .day, value: dayOffset(now), to: cal.startOfDay(for: now)),
              let d = cal.date(bySettingHour: hm.first ?? 9, minute: hm.count > 1 ? hm[1] : 0, second: 0, of: day),
              d > now else { return nil }
        return d
    }

    /// Libellé T3 (`Cte`) : In N minutes/hours/days, This morning/afternoon/evening, Tomorrow, Next week, <Day>, Next <Day>.
    func menuLabel(from now: Date = Date()) -> String {
        if when == "after" {
            let m = minutes
            if m % 1440 == 0 { let n = m / 1440; return "In \(n) day\(n == 1 ? "" : "s")" }
            if m % 60 == 0 { let n = m / 60; return "In \(n) hour\(n == 1 ? "" : "s")" }
            return "In \(m) minute\(m == 1 ? "" : "s")"
        }
        let o = dayOffset(now)
        if o == 0 {
            let h = Int(time.prefix(2)) ?? 9
            return h < 12 ? "This morning" : h < 17 ? "This afternoon" : "This evening"
        }
        if o == 1 { return "Tomorrow" }
        if when == "monday" { return "Next week" }
        return o == 7 ? "Next \(when.capitalized)" : when.capitalized
    }

    /// Détail à droite (T3) : l'heure ("6:00 PM"), ou "Mon 9:00 AM" pour Next week et les délais qui passent minuit.
    var whenLabel: String {
        let now = Date()
        guard let date = t3Target(from: now) else { return "" }
        let atDay = when != "after" && !(dayOffset(now) > 1 && when == "monday")
        // Settings > General > Time format (TimestampFormat, FondationKit).
        let f = TimestampFormat.current
        return atDay || Calendar.current.isDate(date, inSameDayAs: now) ? f.time(date) : f.weekdayTime(date)
    }

    /// Presets visibles, triés par heure de réveil (T3 `wte`).
    static var sortedPresets: [SnoozeOption] {
        let now = Date()
        var seen = Set<Int>()
        // T3 : un seul preset par minute de réveil.
        return load().compactMap { o in o.t3Target(from: now).map { (o, $0) } }.sorted { $0.1 < $1.1 }
            .filter { seen.insert(Int($0.1.timeIntervalSince1970 / 60)).inserted }.map(\.0)
    }
}

/// Libellé de réveil d'un thread en snooze ("6:00 PM", "Mon 9:00 AM").
func sidebarWakeLabel(_ ms: Int64) -> String {
    if ms >= Int64(SidebarAPI.indefinitely.timeIntervalSince1970 * 1000) - 1000 { return "Indefinitely" }
    let date = Date(timeIntervalSince1970: Double(ms) / 1000)
    let f = TimestampFormat.current
    return Calendar.current.isDateInToday(date) ? f.time(date) : (Calendar.current.isDateInTomorrow(date) ? "Tomorrow \(f.time(date))" : f.weekdayTime(date))
}

/// Fond de dialogue T3 (CustomSnoozeDialog, ThreadGroupDialog) : carte 400 pt centrée, voile noir 64 %.
struct SidebarDialog<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var subtitle: String?
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content
    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.64).ignoresSafeArea().onTapGesture(perform: onClose)
            GeometryReader { geo in
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
                        if let subtitle { Text(subtitle).font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme)) }
                    }
                    content()
                }
                .padding(20)
                .frame(width: 420, alignment: .leading)
                .t3PopoverChrome(radius: 12)
                .frame(maxWidth: .infinity)
                .padding(.top, (geo.size.height * 0.25).rounded())
            }
            Button("", action: onClose).keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0)
        }
        .ignoresSafeArea()
    }
}

struct SidebarDialogButton: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var primary = false
    var destructive = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .medium))
                .foregroundStyle(destructive ? Color.white : (primary ? T3.onAccent(scheme) : T3.fg(scheme)))
                .padding(.horizontal, 12).frame(height: 28)
                .background(destructive ? T3.removed : (primary ? T3.accent(scheme) : T3.pill(scheme)))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// CustomSnoozeDialog de T3 (CustomSnoozeDialog.tsx) : "Custom snooze", onglets "Date and time" / "Duration".
/// Date and time : bouton "Date" (calendrier "Choose snooze date") + champ "Time".
/// Duration : "Snooze for" avec Decrease duration / Increase duration, "Unit" Minutes / Hours / Days.
struct CustomSnoozeDialog: View {
    @Environment(\.colorScheme) private var scheme
    let count: Int
    let onSnooze: (Date) -> Void
    let onEditOptions: () -> Void
    let onClose: () -> Void
    @State private var mode = ProcessInfo.processInfo.environment["FONDATION_SNOOZE_MODE"] ?? "date"
    @State private var day = Calendar.current.startOfDay(for: Date().addingTimeInterval(86400))
    @State private var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var amount = "2"
    @State private var unit = "hours"
    @State private var showCalendar = false
    @State private var error: String?

    private var dateTarget: Date {
        let c = Calendar.current
        let hm = c.dateComponents([.hour, .minute], from: time)
        return c.date(bySettingHour: hm.hour ?? 9, minute: hm.minute ?? 0, second: 0, of: day) ?? day
    }

    private var durationSeconds: Double? {
        guard let n = Double(amount.replacingOccurrences(of: ",", with: ".")), n > 0 else { return nil }
        return n * (unit == "minutes" ? 60 : unit == "hours" ? 3600 : 86400)
    }

    var body: some View {
        SidebarDialog(title: "Custom snooze", subtitle: "Choose when snoozed threads return to your inbox.", onClose: onClose) {
            Picker("Schedule type", selection: $mode) {
                Text("Date and time").tag("date")
                Text("Duration").tag("duration")
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityLabel("Schedule type")
            .onChange(of: mode) { _, _ in error = nil }
            if mode == "date" {
                HStack(alignment: .top, spacing: 12) {
                    field("Date") {
                        Button { showCalendar = true } label: {
                            HStack {
                                Text(day.formatted(.dateTime.month(.abbreviated).day().year())).font(.system(size: 13))
                                Spacer()
                                Image(systemName: "calendar").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                            }
                            .padding(.horizontal, 10).frame(height: 32)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(T3.fieldBorder(scheme)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Date")
                        .popover(isPresented: $showCalendar, arrowEdge: .bottom) {
                            DatePicker("", selection: $day, in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date)
                                .datePickerStyle(.graphical).labelsHidden().padding(10)
                                .accessibilityLabel("Choose snooze date")
                                .onChange(of: day) { _, _ in showCalendar = false; error = nil }
                        }
                    }
                    field("Time") {
                        DatePicker("", selection: $time, displayedComponents: .hourAndMinute)
                            .datePickerStyle(.field).labelsHidden().frame(height: 32)
                            .accessibilityLabel("Time")
                            .onChange(of: time) { _, _ in error = nil }
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    field("Snooze for") {
                        HStack(spacing: 0) {
                            stepButton("minus", "Decrease duration") { adjust(-1) }
                            TextField("", text: $amount).textFieldStyle(.plain).multilineTextAlignment(.center)
                                .font(.system(size: 13).monospacedDigit()).frame(maxWidth: .infinity)
                                .accessibilityLabel("Snooze for")
                                .onChange(of: amount) { _, _ in error = nil }
                            stepButton("plus", "Increase duration") { adjust(1) }
                        }
                        .frame(height: 32)
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(T3.fieldBorder(scheme)))
                    }
                    field("Unit") {
                        Picker("Unit", selection: $unit) {
                            Text("Minutes").tag("minutes")
                            Text("Hours").tag("hours")
                            Text("Days").tag("days")
                        }
                        .labelsHidden().pickerStyle(.menu).frame(height: 32)
                        .accessibilityLabel("Unit")
                    }
                }
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(T3.removed)
            }
            HStack {
                Button(action: onEditOptions) {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape").font(.system(size: 11))
                        Text("Edit snooze options").font(.system(size: 12))
                    }
                    .foregroundStyle(T3.fgMuted(scheme))
                }
                .buttonStyle(.plain).accessibilityLabel("Edit snooze options")
                Spacer()
                SidebarDialogButton(title: "Cancel", action: onClose)
                SidebarDialogButton(title: "Snooze", primary: true, action: submit)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func submit() {
        if mode == "date" {
            let t = dateTarget
            guard t > Date() else { error = "Choose a valid date and time in the future."; return }
            onSnooze(t)
        } else {
            guard let secs = durationSeconds else { error = "Enter a positive duration."; return }
            onSnooze(Date().addingTimeInterval(secs))
        }
    }

    private func adjust(_ d: Int) {
        let v = Int(Double(amount) ?? 0) + d
        amount = String(max(0, v)); error = nil
    }

    private func field<C: View>(_ label: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(T3.fg(scheme))
            c()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stepButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(T3.fgMuted(scheme))
                .frame(width: 30, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}

/// ThreadGroupDialog de T3 : nom du groupe, "Create group" / "Rename group".
struct ThreadGroupDialog: View {
    @Environment(\.colorScheme) private var scheme
    let renaming: String?
    let onSave: (String) -> Void
    let onClose: () -> Void
    @State private var name = ""
    @FocusState private var focused: Bool
    var body: some View {
        SidebarDialog(title: renaming == nil ? "New group" : "Rename group", onClose: onClose) {
            TextField("Group name", text: $name)
                .textFieldStyle(.plain).font(.system(size: 14))
                .padding(.horizontal, 10).frame(height: 32)
                .background(T3.fieldBg(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(focused ? T3.focusRing(scheme) : T3.fieldBorder(scheme)))
                .focused($focused)
                .onSubmit(save)
            HStack {
                Spacer()
                SidebarDialogButton(title: "Cancel", action: onClose)
                SidebarDialogButton(title: renaming == nil ? "Create group" : "Save", primary: true, action: save)
            }
        }
        .onAppear { name = renaming ?? ""; DispatchQueue.main.async { focused = true } }
    }
    private func save() {
        let t = name.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        onSave(t)
    }
}

/// Sélecteur de portée "Projects" de T3 (SidebarProjectScopeMenu) : recherche, Add project, All projects,
/// un projet par ligne avec réglages et épingle au survol, No project.
struct ProjectScopeMenu: View {
    @Environment(\.colorScheme) private var scheme
    let projects: [Project]
    @Bindable var state: SidebarState
    let onAddProject: () -> Void
    let onProjectSettings: (Project?) -> Void
    let onClose: () -> Void
    @State private var query = ""
    @FocusState private var focused: Bool

    private var filtered: [Project] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let list = projects.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }
        return list.sorted { (state.isProjectPinned($0.id) ? 0 : 1, $0.name.lowercased()) < (state.isProjectPinned($1.id) ? 0 : 1, $1.name.lowercased()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                T3Icon(name: .search, size: 16, color: T3.fgMuted(scheme).opacity(0.55))
                TextField("Search projects...", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 14)).focused($focused)
                    .accessibilityLabel("Search projects")
            }
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) { Rectangle().fill(focused ? T3.focusRing(scheme) : T3.hairline(scheme)).frame(height: 1) }
            .padding(.horizontal, 12).padding(.top, 10)

            VStack(spacing: 0) {
                let q = query.trimmingCharacters(in: .whitespaces)
                if q.isEmpty || "add project".contains(q.lowercased()) {
                    ScopeRow(title: "Add project", selected: false) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                    } action: { onClose(); onAddProject() }
                }
                if q.isEmpty || "all projects".contains(q.lowercased()) {
                    ScopeRow(title: "All projects", selected: state.scope == "all") {
                        ZStack(alignment: .bottomTrailing) {
                            T3Icon(name: .folder, size: 15, color: T3.fgMuted(scheme))
                            if state.scope == "all" {
                                Image(systemName: "checkmark.circle.fill").font(.system(size: 8)).foregroundStyle(.white, T3.hex(0x3B82F6)).offset(x: 2, y: 2)
                            }
                        }
                    } action: { state.scope = "all"; onClose() }
                }
                ForEach(filtered) { p in
                    ScopeRow(title: p.name, selected: state.scope == p.id, pinned: state.isProjectPinned(p.id),
                             onSettings: { onClose(); onProjectSettings(p) },
                             onPin: { state.toggleProjectPin(p.id) }) {
                        T3ProjectBadge(name: p.name, size: 16)
                    } action: { state.scope = p.id; onClose() }
                }
                if q.isEmpty || "no project".contains(q.lowercased()) {
                    ScopeRow(title: "No project", selected: state.scope == "none", pinned: state.isProjectPinned("none"),
                             onSettings: { onClose(); onProjectSettings(nil) }, onPin: { state.toggleProjectPin("none") }) {
                        RoundedRectangle(cornerRadius: 3).strokeBorder(T3.fgMuted(scheme), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2])).frame(width: 13, height: 13)
                    } action: { state.scope = "none"; onClose() }
                }
                if !q.isEmpty && filtered.isEmpty && !"no project".contains(q.lowercased()) {
                    Text("No matching projects.").font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme)).padding(8)
                }
            }
            .padding(4)
        }
        .frame(width: 286, alignment: .leading)
        .t3PopoverChrome()
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

private struct ScopeRow<Icon: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let selected: Bool
    var pinned = false
    var onSettings: (() -> Void)?
    var onPin: (() -> Void)?
    @ViewBuilder let icon: () -> Icon
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 8) {
            icon().frame(width: 16, height: 16)
            Text(title).font(.system(size: 14)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
            Spacer(minLength: 6)
            if let onSettings, hover {
                Button(action: onSettings) { Image(systemName: "gearshape").font(.system(size: 12)).frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(T3.fgMuted(scheme)).help("Project settings for \(title)")
            }
            if let onPin, hover || pinned {
                Button(action: onPin) {
                    Image(systemName: pinned ? "pin.fill" : "pin").font(.system(size: 11)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(pinned ? T3.fg(scheme) : T3.fgMuted(scheme))
                .help("\(pinned ? "Unpin" : "Pin") \(title) (⇧⌘P)")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(hover ? T3.fg(scheme).opacity(0.09) : (selected ? T3.fg(scheme).opacity(0.06) : .clear))
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hover = $0 }
    }
}

/// Avis d'annulation T3 (pied de sidebar, texte 2xs atténué) : "Settled, ⌘Z to undo".
struct SidebarUndoPill: View {
    @Environment(\.colorScheme) private var scheme
    let undo: SidebarUndo
    let onUndo: () -> Void
    var body: some View {
        // T3 : rangée inversée qui masque d'abord le résumé quand la place manque.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { Text(undo.summary).fixedSize(); undoButton }
            undoButton
        }
        .font(.system(size: 10.5))
        .foregroundStyle(T3.fgMuted(scheme))
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
    private var undoButton: some View {
        Button(action: onUndo) {
            HStack(spacing: 3) {
                Image(systemName: "checkmark.circle").font(.system(size: 9.5))
                Text("⌘Z to undo")
            }
            .fixedSize()
        }
        .buttonStyle(.plain)
        .keyboardShortcut("z", modifiers: .command)
        .help("Undo")
    }
}

// ── Minimap fixe de la timeline (position actuelle) ──

/// Lignes du fil à l'écran, tenues hors de la vue principale : seul le rail se redessine pendant
/// le défilement.
/// Chaque ligne publie son cadre dans le contenu du fil (`contentSpace`) : il ne change qu'au
/// layout. Le contenu publie sa position dans le ScrollView (`viewportSpace`) : toujours à jour,
/// car il n'est jamais déchargé. La partie visible en découle, composer flottant exclu.
/// La LazyVStack garde en cache des lignes hors écran sans les remesurer ni appeler
/// `onDisappear` : quand le contenu au-dessus change (fenêtre de la page qui glisse pendant un
/// tour), leur cadre reste figé à une place désormais occupée par d'autres lignes. Deux lignes ne
/// se chevauchent jamais : en cas de chevauchement, la mesure la plus récente l'emporte.
@MainActor @Observable
final class TimelineMinimapState {
    nonisolated static let contentSpace = "timelineContent"
    nonisolated static let viewportSpace = "timelineViewport"
    /// Cadre vertical de chaque ligne chargée, dans le contenu, et numéro de la mesure.
    var frames: [String: (range: ClosedRange<CGFloat>, seq: Int, owner: UUID)] = [:]
    private var seq = 0
    /// Haut du contenu dans le ScrollView (négatif une fois défilé).
    var contentTop: CGFloat = 0
    /// Hauteur du contenu.
    var contentHeight: CGFloat = 0
    /// Hauteur du ScrollView du fil.
    var viewportHeight: CGFloat = 0
    /// Hauteur cachée par le composer flottant, en bas du ScrollView.
    var bottomInset: CGFloat = 0

    /// `owner` : la vue qui mesure. Quand un tour se termine, sa ligne est recréée sous le même id et
    /// l'ancienne vue disparaît après l'apparition de la nouvelle : elle ne doit pas effacer sa mesure.
    func setFrame(_ id: String, _ r: ClosedRange<CGFloat>?, owner: UUID) {
        guard let r else {
            if frames[id]?.owner == owner { frames[id] = nil }
            return
        }
        if frames[id]?.range != r || frames[id]?.owner != owner { seq += 1; frames[id] = (r, seq, owner) }
    }

    func reset() { frames = [:] }

    /// AppKit timeline (TimelineAppKit.swift): the frames of the rows near the viewport, from its own layout
    /// (rows never overlap there, so they share one measure number). Unchanged frames write nothing.
    private let stackOwner = UUID()
    func replaceFrames(_ ranges: [String: ClosedRange<CGFloat>]) {
        if frames.count == ranges.count, ranges.allSatisfy({ frames[$0.key]?.range == $0.value }) { return }
        seq += 1
        frames = ranges.mapValues { ($0, seq, stackOwner) }
    }

    /// Lignes qui montrent au moins 6 pt (ou toute leur hauteur) entre le haut du fil et le composer.
    var visibleIds: Set<String> {
        // Le retour élastique d'un bord (AppKit) n'est pas toujours renvoyé à SwiftUI : la dernière
        // position connue peut rester hors limites alors que le fil est revenu au bord. Le contenu ne
        // pouvant pas reposer au-delà de ses bords, la position est ramenée dans ses limites.
        let lowest = min(0, viewportHeight - contentHeight)
        let top = -min(0, max(lowest, contentTop)), bottom = top + viewportHeight - bottomInset
        guard bottom > top else { return [] }
        let hits = frames.filter { _, f in
            let overlap = min(f.range.upperBound, bottom) - max(f.range.lowerBound, top)
            return overlap >= min(6, max(1, f.range.upperBound - f.range.lowerBound))
        }
        // Mesures périmées : recouvertes par une mesure plus récente.
        var out = Set<String>()
        for (id, f) in hits {
            let stale = hits.contains { other in
                other.key != id && other.value.seq > f.seq
                    && min(other.value.range.upperBound, f.range.upperBound) - max(other.value.range.lowerBound, f.range.lowerBound) > 1
            }
            if !stale { out.insert(id) }
        }
        return out
    }
}

/// Publie le cadre de la ligne dans le contenu du fil ; le retire quand la LazyVStack la décharge.
private struct MinimapFrame: ViewModifier {
    let state: TimelineMinimapState
    let id: String
    @State private var owner = UUID()
    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: ClosedRange<CGFloat>.self) { proxy in
                let f = proxy.frame(in: .named(TimelineMinimapState.contentSpace))
                return f.minY...max(f.minY, f.maxY)
            } action: { state.setFrame(id, $0, owner: owner) }
            .onDisappear { state.setFrame(id, nil, owner: owner) }
    }
}

extension View {
    func minimapVisibility(_ state: TimelineMinimapState, id: String) -> some View {
        modifier(MinimapFrame(state: state, id: id))
    }
}

/// Rail de la minimap posé par-dessus le fil, centré verticalement. Un repère par ligne de la
/// timeline (mêmes blocs que le fil), pour que la bande couvre exactement les lignes à l'écran.
struct TimelineMinimapOverlay: View {
    let state: TimelineMinimapState
    let items: [TurnItem]
    let workingRunId: String?
    let maxHeight: CGFloat
    /// Compte (provider instance) du fil, et son `driverKind`, pour la marque des réponses dans l'aperçu.
    var threadProvider: String? = nil
    var driverKind: (String) -> String = { $0 }
    let onSelect: (String, TimelineMinimapJump) -> Void

    static func entries(_ items: [TurnItem], workingRunId: String?, threadProvider: String? = nil,
                        driverKind: (String) -> String = { $0 }) -> [TimelineMinimapEntry] {
        // Compte de chaque réponse : celui d'avant le premier relais, puis celui de chaque relais.
        var provider = items.first { $0.kind.type == "handoff" }?.kind.fromProvider ?? threadProvider
        return TimelineBlockCache.blocks(items, workingRunId: workingRunId).map { block in
            switch block {
            case .item(let it):
                if it.kind.type == "handoff", let to = it.kind.toProvider { provider = to }
                let t = it.kind.type
                let kind: TimelineMinimapEntry.Kind = switch t {
                case "user_message": .user
                case "assistant_message": .assistant
                case "approval_request", "user_input_request", "secret_request", "browser_intervention",
                     "feedback_request", "handoff_request", "link_request": .attention
                case "error": .error
                default: .other
                }
                let text = it.kind.text ?? it.kind.title ?? it.kind.message ?? it.kind.summary ?? it.kind.markdown
                // Message utilisateur : son texte entier sur une ligne ; le reste : la première ligne.
                var preview = kind == .user ? TimelineMinimapEntry.collapsed(text) : TimelineMinimapEntry.firstLine(text)
                if preview.isEmpty { preview = t.replacingOccurrences(of: "_", with: " ").capitalized }
                return TimelineMinimapEntry(id: block.id, kind: kind, preview: preview,
                                            driverKind: kind == .assistant ? provider.map(driverKind) : nil)
            case .work(_, let its, _, let running):
                let label = its.compactMap { $0.kind.command ?? $0.kind.path }.first.map { " · \($0)" } ?? ""
                let n = its.count
                return TimelineMinimapEntry(id: block.id, kind: .work,
                                            preview: (running ? "Working" : "Worked") + " · \(n) step\(n == 1 ? "" : "s")\(label)")
            }
        }
    }

    /// Perf: reads nothing that moves with the scroll position. The entries come from a cache and the
    /// position lives in `TimelineMinimapLiveRail`, so a scroll tick never rebuilds the entries.
    var body: some View {
        TimelineMinimapLiveRail(state: state,
                                entries: TimelineMinimapEntryCache.entries(items, workingRunId: workingRunId,
                                                                           threadProvider: threadProvider, driverKind: driverKind),
                                maxHeight: maxHeight, onSelect: onSelect)
            // Marque du provider des réponses dans l'aperçu au survol.
            .environment(\.timelineProviderLogo, TimelineProviderLogo { _, driver, size in
                AnyView(ProviderLogo(provider: driver, size: size))
            })
    }
}

/// Perf: the minimap entries of the last build, kept while the items, the working run, the thread's
/// provider and the provider marks used are the same (`==` on the same array storage is a pointer check).
@MainActor
private enum TimelineMinimapEntryCache {
    private static var items: [TurnItem] = []
    private static var workingRunId: String?
    private static var threadProvider: String?
    /// `driverKind` of each provider the last build asked for.
    private static var drivers: [String: String] = [:]
    private static var entries: [TimelineMinimapEntry] = []

    static func entries(_ items: [TurnItem], workingRunId: String?, threadProvider: String?,
                        driverKind: (String) -> String) -> [TimelineMinimapEntry] {
        if !ChatPerfFlags.legacy, workingRunId == Self.workingRunId, threadProvider == Self.threadProvider,
           items == Self.items, drivers.allSatisfy({ driverKind($0.key) == $0.value }) {
            return entries
        }
        var used: [String: String] = [:]
        let built = TimelineMinimapOverlay.entries(items, workingRunId: workingRunId, threadProvider: threadProvider) { id in
            if let d = used[id] { return d }
            let d = driverKind(id)
            used[id] = d
            return d
        }
        Self.items = items
        Self.workingRunId = workingRunId
        Self.threadProvider = threadProvider
        Self.drivers = used
        Self.entries = built
        return built
    }
}

/// The only minimap view that reads the scroll position (`visibleIds` follows `contentTop`).
private struct TimelineMinimapLiveRail: View {
    let state: TimelineMinimapState
    let entries: [TimelineMinimapEntry]
    let maxHeight: CGFloat
    let onSelect: (String, TimelineMinimapJump) -> Void

    var body: some View {
        TimelineMinimapRail(entries: entries, visibleIds: state.visibleIds, maxHeight: maxHeight, onSelect: onSelect)
            .equatable()
    }
}

/// `TimelineMinimapView` behind an equality check on its data: a scroll tick that leaves the same rows
/// on screen skips the marks. `onSelect` reads the current state when called, so it is left out.
private struct TimelineMinimapRail: View, Equatable {
    let entries: [TimelineMinimapEntry]
    let visibleIds: Set<String>
    let maxHeight: CGFloat
    let onSelect: (String, TimelineMinimapJump) -> Void

    nonisolated static func == (lhs: TimelineMinimapRail, rhs: TimelineMinimapRail) -> Bool {
        lhs.maxHeight == rhs.maxHeight && lhs.visibleIds == rhs.visibleIds && lhs.entries == rhs.entries
    }

    var body: some View {
        TimelineMinimapView(entries: entries, visibleIds: visibleIds, maxHeight: maxHeight, onSelect: onSelect)
    }
}

// ── Composer givré ──

/// Flou réel du contenu de la fenêtre situé derrière la vue (le fil qui défile sous le composer).
struct WithinWindowBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .withinWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }
}

/// Surface du composer flottant : verre dépoli translucide (le texte derrière reste deviné, flouté),
/// voile léger aux couleurs du thème, reflet intérieur en haut, bordure fine et ombre douce.
struct FrostedComposerSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = 16

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                ZStack {
                    WithinWindowBlur(material: scheme == .dark ? .hudWindow : .popover)
                    // Voile du thème : assez léger pour laisser deviner le fil, assez dense pour lire la saisie.
                    T3.newComposerBg(scheme).opacity(scheme == .dark ? 0.52 : 0.62)
                }
                .clipShape(shape)
                .shadow(color: .black.opacity(scheme == .dark ? 0.38 : 0.10), radius: 18, y: 8)
                .shadow(color: .black.opacity(scheme == .dark ? 0.20 : 0.05), radius: 2, y: 1)
            }
            .clipShape(shape)
            // Reflet intérieur (haut) puis bordure fine.
            .overlay(shape.strokeBorder(LinearGradient(
                colors: scheme == .dark ? [Color.white.opacity(0.16), Color.white.opacity(0.03)]
                                        : [Color.white.opacity(0.95), Color.white.opacity(0.35)],
                startPoint: .top, endPoint: .bottom), lineWidth: 1).padding(1))
            .overlay(shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.10), lineWidth: 1))
    }
}

extension View {
    func frostedComposerSurface(radius: CGFloat = 16) -> some View { modifier(FrostedComposerSurface(radius: radius)) }
}
