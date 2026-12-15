import FondationKit
import SwiftUI
import UIKit

// [ios-screens] Écran ThreadTerminal de T3 (features/terminal/ThreadTerminalRouteScreen.tsx) :
// barre "Terminal" + sous-titre, menu "Terminal options" (Text size A- / A+, sessions, Open new terminal,
// Close terminal), surface du terminal plein écran, barre d'accessoires du clavier (cmd/ctrl, flèches, esc,
// tab, clear, ~ | / -, Paste, Dismiss keyboard), "Attach visible output" et feuille "Terminal output"
// (TerminalContextSheet.tsx) qui joint des lignes choisies au brouillon du fil.

enum MobileTerminalPrefs {
    static let defaultSize = 10.5   // terminalPreferences.ts
    static let step = 0.5
    static let minSize = 6.0
    static let maxSize = 14.0
    static let contextMaxChars = 20_000 // COMPOSER_CONTEXT_TERMINAL_TEXT_MAX_CHARS
}

struct MobileScreensTerminalScreen: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    let initialTerminalId: String?
    @Environment(\.dismiss) private var dismiss
    @AppStorage("fondation.mobile.terminal.fontSize") private var fontSize = MobileTerminalPrefs.defaultSize
    @State private var sessions: [String] = []
    @State private var terminalId: String?
    @State private var loading = true
    @State private var input = ""
    @State private var pendingCtrl = false
    @State private var captured: String?
    @State private var confirmClose = false
    @State private var closeFailed = false
    /// [chat-ui] Clavier du terminal : champ UIKit caché qui envoie chaque touche au PTY (MobileTerminalKeyInput).
    @State private var keyboard = false
    /// [chat-ui] Pincement : taille de départ du geste en cours.
    @State private var pinchBase: Double?
    /// [chat-ui] Grille demandée au démon (colonnes, lignes), d'après la taille de la surface et de la police.
    @State private var grid: (cols: UInt16, rows: UInt16)?
    @State private var surfaceSize: CGSize = .zero
    @State private var copiedScreen = false
    @Environment(\.scenePhase) private var scenePhase
    /// T3 ThreadTerminalRouteScreen : droits terminal de la connexion (terminal:read, terminal:operate).
    @State private var access: MobileTerminalAccess = .checking
    /// État de chaque terminal (T3 terminalMenu.ts), relu toutes les 2 s tant que l'écran est visible.
    @State private var statuses: [String: TerminalSessionStatus] = [:]
    @State private var sessionsError: String?
    @State private var sessionsPending = true
    /// Ligne saisie dans la surface texte de repli (T3 FallbackTerminalSurface).
    @State private var fallbackLine = ""

    private var thread: ThreadSummary? {
        store.shell?.activeThreads.first { $0.id == threadId }
            ?? store.settledThreads.first { $0.id == threadId }
            ?? (store.currentPage?.thread.id == threadId ? store.currentPage?.thread : nil)
    }

    private var workspaceRoot: String? {
        if let w = thread?.worktreePath, !w.isEmpty { return w }
        let pid = thread?.projectId
        return store.shell?.projects.first { $0.id == pid }?.rootPath
    }

    private var folderName: String { workspaceRoot.map { ($0 as NSString).lastPathComponent } ?? "" }
    private var prefix: String { "mterm_\(threadId)" }

    var body: some View {
        content
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbarBackground(T3M.screen, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.left").foregroundStyle(T3M.fg) }
                        .accessibilityLabel("Back to chat")
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Terminal").font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.fg)
                        if !subtitle.isEmpty {
                            Text(subtitle).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
                if workspaceRoot != nil {
                    ToolbarItem(placement: .topBarTrailing) { optionsMenu }
                }
            }
            .alert(closeTitle, isPresented: $confirmClose) {
                Button("Cancel", role: .cancel) {}
                Button("Confirm", role: .destructive) { closeCurrent() }
            } message: {
                Text("This stops the running process and clears its history.")
            }
            .alert("Couldn't close terminal", isPresented: $closeFailed) {
                Button("OK", role: .cancel) {}
            } message: { Text("Check the connection and try again.") }
            .sheet(item: Binding(get: { captured.map { MobileCapturedOutput(text: $0) } }, set: { captured = $0?.text })) { c in
                MobileTerminalContextSheet(text: c.text, terminalLabel: label(for: terminalId ?? "")) { snippet, a, b, body in
                    captured = nil
                    // [ios-screens] élément de contexte "terminal" (T3 ComposerContextRecord), même texte pour le fournisseur.
                    var r = ComposerContextRecord(kind: "terminal")
                    r.terminalLabel = label(for: terminalId ?? ""); r.lineStart = a; r.lineEnd = b; r.text = body; r.prompt = snippet
                    NotificationCenter.default.post(name: .fondationAddComposerContext, object: r)
                    dismiss()
                }
            }
            .task(id: "\(workspaceRoot ?? "")|\(MobileConnectionPhase.of(store) == .connected)") {
                guard MobileConnectionPhase.of(store) == .connected else { return }
                access = await MobileTerminalAccess.load(store.baseURL)
                guard access.canRead else { return }
                await bootstrap()
                // [chat-ui] Reconnexion (tunnel revenu) : l'écran est relu, rien ne reste figé.
                await resync()
            }
            .task(id: access.canRead) {
                // [ios-parity2] Statuts des terminaux (Ready, Task running, Exited...) relus en continu.
                while !Task.isCancelled && access.canRead {
                    await refreshStatuses()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // [chat-ui] Retour au premier plan : sessions et écran relus (le flux a pu manquer des mises à jour).
                if phase == .active { Task { await resync() } }
            }
    }

    private var subtitle: String { [thread?.title, folderName.isEmpty ? nil : folderName].compactMap { $0 }.joined(separator: " · ") }

    private var closeTitle: String { "Close terminal \"\(label(for: terminalId ?? ""))\"?" }

    @ViewBuilder
    private var content: some View {
        if MobileConnectionPhase.of(store) != .connected {
            // T3 ThreadTerminalRouteScreen : EnvironmentConnectionNotice si l'environnement n'est pas prêt.
            MobileScreensConnectionNotice(environment: store.environmentLabel, phase: MobileConnectionPhase.of(store),
                                          error: store.lastError, resource: .terminal) { store.retryConnectionNow() }
        } else if workspaceRoot == nil && thread == nil {
            MobileScreensEmptyState(title: "Thread unavailable", detail: "This terminal route needs an active thread and workspace.")
        } else if workspaceRoot == nil {
            MobileScreensEmptyState(title: "Terminal unavailable",
                                    detail: "This thread does not have a workspace root yet, so there is nowhere to open a shell.")
        } else if case .checking = access {
            MobileScreensEmptyState(title: "Checking terminal access", detail: "Waiting for this connection's permissions.")
        } else if !access.canRead {
            if case .failed(let error) = access {
                MobileScreensEmptyState(title: "Could not check terminal access", detail: error)
            } else {
                MobileScreensEmptyState(title: "Terminal access unavailable",
                                        detail: "This connection does not have permission to view terminals.")
            }
        } else if let error = sessionsError, terminalId == nil {
            MobileScreensEmptyState(title: "Could not load terminals", detail: error)
        } else if sessionsPending && terminalId == nil {
            MobileScreensEmptyState(title: "Loading terminals", detail: "Reading existing terminal sessions.")
        } else if !access.canOperate && terminalId == nil {
            MobileScreensEmptyState(title: "No terminal sessions",
                                    detail: "Existing terminals will appear here when another client opens one.")
        } else if loading || terminalId == nil {
            VStack(spacing: 12) {
                ProgressView().tint(T3M.muted)
                Text("Opening terminal…").font(.system(size: 14)).foregroundStyle(T3M.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let tid = terminalId {
            VStack(spacing: 0) {
                if sessions.count > 1 { sessionTabs }
                if let line = surfaceStatusLine(tid) {
                    Text(line)
                        .font(.system(size: 11)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.top, 6)
                }
                if store.terminalSnapshots[tid] == nil && !loading && access.canOperate {
                    fallbackSurface(tid)
                } else {
                    surface(tid)
                }
                if statuses[tid].map({ !$0.isRunning }) == true && access.canOperate {
                    Button { Task { await restart(tid) } } label: {
                        Label("Open terminal", systemImage: "arrow.clockwise")
                            .font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .mobileScreensGlass(Capsule(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16).padding(.bottom, 8)
                } else if !access.canOperate {
                    EmptyView()
                } else if keyboard {
                    accessoryBar(tid)
                } else {
                    HStack {
                        Button {
                            let text = (store.terminalSnapshots[tid]?.lines ?? []).joined(separator: "\n")
                            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                MobileThreadPRLinks.alert("No terminal output", "There is no visible output to attach.")
                            } else { captured = text }
                        } label: {
                            Text("Attach visible output").font(.system(size: 15)).foregroundStyle(T3M.fg)
                        }
                        .frame(minHeight: 44)
                        .padding(.horizontal, 16)
                        Spacer()
                        Button { keyboard = true } label: {
                            Image(systemName: "keyboard").font(.system(size: 18)).foregroundStyle(T3M.fg)
                                .frame(width: 56, height: 56)
                                .mobileScreensGlass(Circle(), interactive: true)
                        }
                        .accessibilityLabel("Show keyboard")
                        .padding(.trailing, 16)
                    }
                    .padding(.bottom, 8)
                }
            }
        }
    }

    /// [chat-ui] Surface du terminal : grille du démon (police monospace, curseur bloc), ajustée à l'écran
    /// (colonnes et lignes envoyées au PTY), pincement pour zoomer, appui pour ouvrir le clavier.
    private func surface(_ tid: String) -> some View {
        let snap = store.terminalSnapshots[tid]
        let lines = snap?.lines ?? []
        let cursorRow = Int(snap?.cursorRow ?? 0)
        let cursorCol = Int(snap?.cursorCol ?? 0)
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView([.vertical]) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { row, line in
                            Text(row == cursorRow && keyboard ? Self.withCursor(line, col: cursorCol) : AttributedString(line.isEmpty ? " " : line))
                                .font(.system(size: fontSize, design: .monospaced))
                                .foregroundStyle(Color(white: 0.92))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(row)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.never)
                .accessibilityLabel("Terminal")
                .onChange(of: lines.count) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: keyboard) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .contentShape(Rectangle())
            .onTapGesture { if access.canOperate && statuses[tid]?.isRunning != false { keyboard = true } }
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        let base = pinchBase ?? fontSize
                        if pinchBase == nil { pinchBase = fontSize }
                        let next = (base * v.magnification * 2).rounded() / 2
                        fontSize = min(MobileTerminalPrefs.maxSize, max(MobileTerminalPrefs.minSize, next))
                    }
                    .onEnded { _ in pinchBase = nil; fit(tid) }
            )
            .background(alignment: .bottomLeading) {
                MobileTerminalKeyInput(focused: $keyboard,
                                       onText: { send($0 == "\n" ? "\r" : $0, to: tid) },
                                       onKey: { send($0, to: tid) })
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .accessibilityLabel("Terminal input")
            }
            .onAppear { surfaceSize = geo.size; fit(tid) }
            .onChange(of: geo.size) { _, s in surfaceSize = s; fit(tid) }
            .onChange(of: fontSize) { fit(tid) }
            .onChange(of: tid) { grid = nil; fit(tid) }
        }
    }

    /// Ligne avec le curseur (bloc clair sur le caractère courant).
    static func withCursor(_ line: String, col: Int) -> AttributedString {
        var chars = Array(line)
        if chars.count <= col { chars += Array(repeating: " ", count: col - chars.count + 1) }
        var before = AttributedString(String(chars[..<col]))
        var cur = AttributedString(String(chars[col]))
        cur.backgroundColor = Color(white: 0.85)
        cur.foregroundColor = .black
        let after = AttributedString(String(chars[(col + 1)...]))
        before.append(cur)
        before.append(after)
        return before
    }

    /// Colonnes et lignes qui tiennent dans la surface à la taille de police courante.
    private static func gridFor(size: CGSize, fontSize: Double) -> (cols: UInt16, rows: UInt16)? {
        guard size.width > 40, size.height > 40 else { return nil }
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let cw = ("M" as NSString).size(withAttributes: [.font: font]).width
        let lh = font.lineHeight
        let cols = Int((size.width - 16) / max(cw, 1))
        let rows = Int((size.height - 12) / max(lh, 1))
        return (UInt16(min(max(cols, 20), 300)), UInt16(min(max(rows, 8), 200)))
    }

    /// [chat-ui] Envoie la taille de grille au PTY quand elle change (rotation, clavier, zoom).
    private func fit(_ tid: String) {
        guard let g = Self.gridFor(size: surfaceSize, fontSize: fontSize) else { return }
        if let cur = grid, cur.cols == g.cols, cur.rows == g.rows { return }
        grid = g
        Task {
            // Petit délai : un pincement ou une rotation envoient une seule taille finale.
            try? await Task.sleep(for: .milliseconds(180))
            guard let now = grid, now.cols == g.cols, now.rows == g.rows else { return }
            await store.resizeTerminal(terminalId: tid, cols: g.cols, rows: g.rows)
        }
    }

    /// [chat-ui] Onglets des terminaux de ce fil (plusieurs shells), "+" pour en ouvrir un autre.
    private var sessionTabs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(sessions, id: \.self) { s in
                    Button { terminalId = s } label: {
                        Text(label(for: s))
                            .font(.system(size: 13, weight: s == terminalId ? .semibold : .regular))
                            .foregroundStyle(s == terminalId ? T3M.fg : T3M.muted)
                            .padding(.horizontal, 12).frame(height: 30)
                            .background(s == terminalId ? T3M.groupedCard : .clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(s == terminalId ? .isSelected : [])
                }
                if access.canOperate {
                    Button { Task { await openNew() } } label: {
                        Image(systemName: "plus").font(.system(size: 13, weight: .medium)).foregroundStyle(T3M.muted)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open new terminal")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .scrollIndicators(.never)
        .overlay(alignment: .bottom) { Rectangle().fill(T3M.border).frame(height: 1) }
    }

    /// [chat-ui] Relit les sessions et l'écran courant (reprise, reconnexion du tunnel).
    private func resync() async {
        guard MobileConnectionPhase.of(store) == .connected, terminalId != nil else { return }
        let list = await listSessions()
        if !list.isEmpty { sessions = list }
        guard let t = terminalId else { return }
        if await store.refreshTerminalSnapshot(terminalId: t) == false {
            // Terminal fermé côté Mac (redémarrage du démon) : on rouvre le même id dans le même dossier.
            if let root = workspaceRoot { await store.openTerminal(terminalId: t, cwd: root) }
        }
        grid = nil
        fit(t)
    }

    private func copyScreen(_ tid: String) {
        let text = (store.terminalSnapshots[tid]?.lines ?? []).map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .joined(separator: "\n").trimmingCharacters(in: .newlines)
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        copiedScreen = true
        Task { try? await Task.sleep(for: .seconds(1.2)); copiedScreen = false }
    }

    private struct Key: Identifiable { let id: String; let label: String; let data: String? }
    private static let keys: [Key] = [
        .init(id: "ctrl", label: "ctrl", data: nil),
        .init(id: "up", label: "↑", data: "\u{1b}[A"), .init(id: "down", label: "↓", data: "\u{1b}[B"),
        .init(id: "left", label: "←", data: "\u{1b}[D"), .init(id: "right", label: "→", data: "\u{1b}[C"),
        .init(id: "esc", label: "esc", data: "\u{1b}"), .init(id: "tab", label: "tab", data: "\t"),
        .init(id: "clear", label: "clear", data: nil),
        .init(id: "tilde", label: "~", data: "~"), .init(id: "pipe", label: "|", data: "|"),
        .init(id: "slash", label: "/", data: "/"), .init(id: "dash", label: "-", data: "-"),
    ]

    private func accessoryBar(_ tid: String) -> some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Self.keys) { k in
                        Button { press(k, tid: tid) } label: {
                            Text(k.id == "ctrl" || k.id == "clear" ? k.label.uppercased() : k.label)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(k.id == "ctrl" && pendingCtrl ? .white : T3M.fg)
                                .frame(minWidth: k.label.count > 1 ? 56 : 44, minHeight: 36)
                                .background(k.id == "ctrl" && pendingCtrl ? T3M.primary : T3M.groupedCard, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(k.label)
                    }
                }
            }
            .scrollIndicators(.never)
            Button { copyScreen(tid) } label: {
                Image(systemName: copiedScreen ? "checkmark" : "doc.on.doc").frame(width: 40, height: 36)
            }
                .accessibilityLabel(copiedScreen ? "Copied" : "Copy screen")
            Button {
                if let s = UIPasteboard.general.string, !s.isEmpty { send(s, to: tid) }
            } label: { Image(systemName: "doc.on.clipboard").frame(width: 40, height: 36) }
                .accessibilityLabel("Paste")
            Button { keyboard = false } label: { Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 36) }
                .accessibilityLabel("Dismiss keyboard")
        }
        .foregroundStyle(T3M.fg)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.black)
        .overlay(alignment: .top) { Rectangle().fill(T3M.border).frame(height: 1) }
    }

    private var optionsMenu: some View {
        Menu {
            Section("Text size") {
                ControlGroup {
                    Button("A- \(String(format: "%.1f", max(MobileTerminalPrefs.minSize, fontSize - MobileTerminalPrefs.step))) pt") {
                        fontSize = max(MobileTerminalPrefs.minSize, fontSize - MobileTerminalPrefs.step)
                    }
                    .disabled(fontSize <= MobileTerminalPrefs.minSize)
                    Button("A+ \(String(format: "%.1f", min(MobileTerminalPrefs.maxSize, fontSize + MobileTerminalPrefs.step))) pt") {
                        fontSize = min(MobileTerminalPrefs.maxSize, fontSize + MobileTerminalPrefs.step)
                    }
                    .disabled(fontSize >= MobileTerminalPrefs.maxSize)
                }
            }
            Section {
                ForEach(sessions, id: \.self) { s in
                    Button { terminalId = s } label: {
                        Label {
                            Text(label(for: s))
                            Text([statusLabel(s), folderName].filter { !$0.isEmpty }.joined(separator: " · "))
                        } icon: { Image(systemName: s == terminalId ? "checkmark" : "apple.terminal") }
                    }
                }
                if access.canOperate { Button { Task { await openNew() } } label: {
                    Label {
                        Text("Open new terminal")
                        Text(folderName.isEmpty ? "Start another shell in this workspace" : "Start another shell in \(folderName)")
                    } icon: { Image(systemName: "plus") }
                } }
            }
            if terminalId != nil && access.canOperate {
                Section {
                    Button(role: .destructive) { confirmClose = true } label: { Label("Close terminal", systemImage: "trash") }
                }
            }
        } label: {
            Image(systemName: "apple.terminal").foregroundStyle(T3M.fg)
        }
        .accessibilityLabel("Terminal options")
    }

    /// T3 getTerminalStatusLabel : statut lu sur le démon, « Not started » pour un terminal qu'il ne connaît plus.
    private func statusLabel(_ id: String) -> String {
        (statuses[id] ?? TerminalSessionStatus(terminalId: id, status: statuses.isEmpty ? "running" : "closed")).label
    }

    /// T3 FallbackTerminalSurface statusLabel : lecture seule, repli texte ou shell arrêté.
    private func surfaceStatusLine(_ tid: String) -> String? {
        if !access.canOperate { return "Viewing terminal output." }
        if let st = statuses[tid], !st.isRunning { return "Open terminal to start a shell." }
        if store.terminalSnapshots[tid] == nil && !loading { return "Native terminal unavailable. Using text fallback." }
        return nil
    }

    /// Surface texte de repli quand la grille du démon est illisible : sortie brute et saisie ligne par ligne.
    private func fallbackSurface(_ tid: String) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                Text("$ ").font(.system(size: fontSize, design: .monospaced)).foregroundStyle(Color(white: 0.92))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            HStack(spacing: 8) {
                TextField("type and press return", text: $fallbackLine)
                    .font(.system(size: 14, design: .monospaced)).foregroundStyle(Color(white: 0.92))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.send)
                    .onSubmit { send(fallbackLine + "\r", to: tid); fallbackLine = "" }
            }
            .padding(10)
            .overlay(alignment: .top) { Rectangle().fill(T3M.border).frame(height: 1) }
        }
        .task(id: tid) { await store.refreshTerminalSnapshot(terminalId: tid) }
    }

    private func refreshStatuses() async {
        switch await store.fetchTerminalStatuses() {
        case .success(let rows):
            statuses = Dictionary(rows.map { ($0.terminalId, $0) }, uniquingKeysWith: { a, _ in a })
        case .failure(.forbidden):
            access = .granted(read: false, operate: false)
        case .failure:
            break
        }
    }

    /// Shell terminé (Exited, Error) : le même terminal est relancé dans le dossier du fil.
    private func restart(_ tid: String) async {
        guard let root = workspaceRoot else { return }
        await store.closeTerminal(terminalId: tid)
        let g = Self.gridFor(size: surfaceSize, fontSize: fontSize) ?? (48, 40)
        await store.openTerminal(terminalId: tid, cwd: root, cols: g.cols, rows: g.rows)
        await refreshStatuses()
    }

    private func label(for id: String) -> String {
        guard let i = sessions.firstIndex(of: id) else { return "Terminal" }
        return i == 0 ? "Terminal" : "Terminal \(i + 1)"
    }

    private func press(_ k: Key, tid: String) {
        switch k.id {
        case "ctrl": pendingCtrl.toggle()
        case "clear": Task { await store.clearTerminal(terminalId: tid) }
        default: if let d = k.data { send(d, to: tid) }
        }
    }

    private func send(_ text: String, to tid: String) {
        var out = text
        if pendingCtrl, let c = text.lowercased().unicodeScalars.first, c.value >= 97, c.value <= 122 {
            out = String(UnicodeScalar(c.value - 96)!)
            pendingCtrl = false
        }
        Task { await store.writeTerminal(terminalId: tid, input: out) }
    }

    private func bootstrap() async {
        guard let root = workspaceRoot else { return }
        guard terminalId == nil else { return }
        sessionsPending = true
        sessionsError = nil
        let listed = await loadSessions()
        sessionsPending = false
        guard let existing = listed else { return }
        sessions = existing
        // Lecture seule (terminal:read sans terminal:operate) : rien n'est ouvert, on suit un terminal existant.
        guard access.canOperate else {
            terminalId = existing.first
            if let t = terminalId { await store.refreshTerminalSnapshot(terminalId: t) }
            loading = false
            return
        }
        if let want = initialTerminalId, existing.contains(want) {
            terminalId = want
        } else if let first = existing.first {
            terminalId = first
        } else {
            await openNew(cwd: root)
        }
        if let t = terminalId, store.terminalSnapshots[t] == nil {
            await store.openTerminal(terminalId: t, cwd: root)
        }
        loading = false
        if let cmd = ProcessInfo.processInfo.environment["FONDATION_TERMINAL_INPUT"], let t = terminalId {
            try? await Task.sleep(for: .milliseconds(600))
            await store.writeTerminal(terminalId: t, input: cmd + "\r")
        }
    }

    private func openNew(cwd: String? = nil) async {
        guard let root = cwd ?? workspaceRoot else { return }
        var n = sessions.count + 1
        var id = "\(prefix)_\(n)"
        while sessions.contains(id) { n += 1; id = "\(prefix)_\(n)" }
        let g = Self.gridFor(size: surfaceSize, fontSize: fontSize) ?? (48, 40)
        await store.openTerminal(terminalId: id, cwd: root, cols: g.cols, rows: g.rows)
        sessions.append(id)
        terminalId = id
    }

    private func closeCurrent() {
        guard let t = terminalId else { return }
        Task {
            await store.closeTerminal(terminalId: t)
            let left = await listSessions()
            if left.contains(t) { closeFailed = true; return }
            sessions = left
            if let next = left.first { terminalId = next } else { dismiss() }
        }
    }

    /// Liste des terminaux de ce fil, ou nil (avec `sessionsError`) si le démon ne répond pas.
    private func loadSessions() async -> [String]? {
        switch await store.fetchTerminalStatuses() {
        case .success(let rows):
            statuses = Dictionary(rows.map { ($0.terminalId, $0) }, uniquingKeysWith: { a, _ in a })
            return rows.map(\.terminalId).filter { $0.hasPrefix(prefix) }.sorted { a, b in
                (Int(a.split(separator: "_").last ?? "") ?? 0) < (Int(b.split(separator: "_").last ?? "") ?? 0)
            }
        case .failure(.forbidden):
            access = .granted(read: false, operate: false)
            return nil
        case .failure(.failed(let message)):
            sessionsError = message
            return nil
        }
    }

    private func listSessions() async -> [String] {
        guard let (d, r) = try? await URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/terminals")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let ids = try? JSONDecoder().decode([String].self, from: d) else { return sessions }
        return ids.filter { $0.hasPrefix(prefix) }.sorted { a, b in
            (Int(a.split(separator: "_").last ?? "") ?? 0) < (Int(b.split(separator: "_").last ?? "") ?? 0)
        }
    }
}

private struct MobileCapturedOutput: Identifiable { let text: String; var id: String { text } }

/// TerminalContextSheet.tsx : choisir une plage de lignes (premier puis dernier appui) et la joindre au brouillon.
struct MobileTerminalContextSheet: View {
    let text: String
    let terminalLabel: String
    let onAttach: (String, Int, Int, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var start = 0
    @State private var end = 0
    @State private var anchor: Int?

    private var lines: [String] {
        var t = text
        while t.hasSuffix("\n") { t.removeLast() }
        return t.components(separatedBy: "\n")
    }

    private var selected: String { lines[min(start, lines.count - 1)...min(end, lines.count - 1)].joined(separator: "\n") }
    private var tooLarge: Bool { selected.count > MobileTerminalPrefs.contextMaxChars }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Tap the first and last line to select a range.")
                            .font(.system(size: 14)).foregroundStyle(T3M.muted).padding(.bottom, 16)
                        VStack(spacing: 0) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                                let on = i >= start && i <= end
                                Button {
                                    if let a = anchor { start = min(a, i); end = max(a, i); anchor = nil } else { anchor = i; start = i; end = i }
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                                        Text("\(i + 1)").font(.system(size: 14, design: .monospaced)).foregroundStyle(T3M.muted)
                                            .frame(width: 32, alignment: .trailing)
                                        Text(line.isEmpty ? " " : line).font(.system(size: 14, design: .monospaced)).foregroundStyle(T3M.fg)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(on ? T3M.primary.opacity(0.1) : .clear)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Line \(i + 1): \(line)")
                                .accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }
                        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
                }
                VStack(spacing: 12) {
                    if tooLarge {
                        Text("Select fewer lines to fit the context limit.").font(.system(size: 14)).foregroundStyle(T3M.muted)
                    }
                    Button {
                        let label = "\(terminalLabel) · visible lines \(start + 1)–\(end + 1)"
                        onAttach("```\(label)\n\(selected)\n```", start + 1, end + 1, selected)
                    } label: {
                        Text("Attach selected output").font(.system(size: 16, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 48)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || tooLarge)
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 16)
                .overlay(alignment: .top) { Rectangle().fill(T3M.border).frame(height: 1) }
            }
            .background(T3M.screen.ignoresSafeArea())
            .navigationTitle("Terminal output")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
            .onAppear { start = 0; end = max(0, lines.count - 1) }
        }
        .presentationDetents([.large])
    }
}

/// EmptyState de T3 (titre + détail centrés).
struct MobileScreensEmptyState: View {
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg)
            Text(detail).font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3M.screen.ignoresSafeArea())
    }
}

// MARK: - [chat-ui] Clavier brut du terminal

/// Champ texte UIKit invisible : chaque touche part tout de suite au PTY (pas de ligne à valider),
/// Retour arrière envoie DEL même champ vide, Retour envoie CR. Clavier ASCII sans correction ni
/// majuscule automatique. Un clavier matériel (iPad) a aussi les flèches, Échap et Tab.
struct MobileTerminalKeyInput: UIViewRepresentable {
    @Binding var focused: Bool
    let onText: (String) -> Void
    let onKey: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TerminalKeyField {
        let f = TerminalKeyField()
        f.autocorrectionType = .no
        f.autocapitalizationType = .none
        f.spellCheckingType = .no
        f.smartQuotesType = .no
        f.smartDashesType = .no
        f.smartInsertDeleteType = .no
        f.keyboardType = .asciiCapable
        f.keyboardAppearance = .dark
        f.returnKeyType = .default
        f.inputAssistantItem.leadingBarButtonGroups = []
        f.inputAssistantItem.trailingBarButtonGroups = []
        f.delegate = context.coordinator
        f.tintColor = .clear
        // Texte arrivé sans insertText (dictée, collage du menu, outils d'automatisation) : envoyé puis vidé.
        f.addTarget(f, action: #selector(TerminalKeyField.flushText), for: .editingChanged)
        return f
    }

    func updateUIView(_ f: TerminalKeyField, context: Context) {
        context.coordinator.parent = self
        f.onText = onText
        f.onKey = onKey
        if focused && !f.isFirstResponder {
            DispatchQueue.main.async { f.becomeFirstResponder() }
        } else if !focused && f.isFirstResponder {
            DispatchQueue.main.async { f.resignFirstResponder() }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: MobileTerminalKeyInput
        init(_ p: MobileTerminalKeyInput) { parent = p }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onText("\r")
            return false
        }
        func textFieldDidEndEditing(_ textField: UITextField) {
            if parent.focused { DispatchQueue.main.async { self.parent.focused = false } }
        }
        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !parent.focused { DispatchQueue.main.async { self.parent.focused = true } }
        }
    }
}

final class TerminalKeyField: UITextField {
    var onText: (String) -> Void = { _ in }
    var onKey: (String) -> Void = { _ in }

    override func insertText(_ text: String) { onText(text) }
    @objc func flushText() {
        guard let t = text, !t.isEmpty else { return }
        text = ""
        onText(t)
    }
    override func deleteBackward() { onKey("\u{7f}") }
    /// Toujours "du texte" : Retour arrière reste actif sur un champ vide.
    override var hasText: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let map: [(String, String)] = [
            (UIKeyCommand.inputUpArrow, "\u{1b}[A"), (UIKeyCommand.inputDownArrow, "\u{1b}[B"),
            (UIKeyCommand.inputRightArrow, "\u{1b}[C"), (UIKeyCommand.inputLeftArrow, "\u{1b}[D"),
            (UIKeyCommand.inputEscape, "\u{1b}"), ("\t", "\t"),
        ]
        var cmds = map.map { input, _ in
            let c = UIKeyCommand(input: input, modifierFlags: [], action: #selector(hardwareKey(_:)))
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
        // Ctrl+lettre sur clavier matériel.
        for scalar in UnicodeScalar("a").value...UnicodeScalar("z").value {
            let c = UIKeyCommand(input: String(UnicodeScalar(scalar)!), modifierFlags: .control, action: #selector(hardwareKey(_:)))
            c.wantsPriorityOverSystemBehavior = true
            cmds.append(c)
        }
        return cmds
    }

    @objc private func hardwareKey(_ c: UIKeyCommand) {
        guard let input = c.input else { return }
        if c.modifierFlags.contains(.control), let s = input.unicodeScalars.first {
            onKey(String(UnicodeScalar(s.value - 96)!))
            return
        }
        switch input {
        case UIKeyCommand.inputUpArrow: onKey("\u{1b}[A")
        case UIKeyCommand.inputDownArrow: onKey("\u{1b}[B")
        case UIKeyCommand.inputRightArrow: onKey("\u{1b}[C")
        case UIKeyCommand.inputLeftArrow: onKey("\u{1b}[D")
        case UIKeyCommand.inputEscape: onKey("\u{1b}")
        case "\t": onKey("\t")
        default: break
        }
    }
}

/// Droits terminal de la connexion (T3 canReadTerminal / canOperateTerminal), d'après GET /api/connection/scopes.
enum MobileTerminalAccess: Equatable {
    case checking
    case failed(String)
    case granted(read: Bool, operate: Bool)

    var canOperate: Bool { if case .granted(_, let o) = self { return o }; return false }
    var canRead: Bool { if case .granted(let r, let o) = self { return r || o }; return false }

    static func load(_ base: URL) async -> MobileTerminalAccess {
        #if DEBUG
        if let forced = ProcessInfo.processInfo.environment["FONDATION_TERMINAL_ACCESS"] {
            switch forced {
            case "read": return .granted(read: true, operate: false)
            case "none": return .granted(read: false, operate: false)
            case "fail": return .failed("The environment did not answer.")
            default: break
            }
        }
        #endif
        struct R: Decodable { let scopes: [String] }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(from: base.appendingPathComponent("api/connection/scopes")) } catch {
            return .failed(error.localizedDescription)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // Démon sans portées (ancienne version) : tout est permis, comme MobileThreadB2Scopes.
        if code == 404 { return .granted(read: true, operate: true) }
        guard code == 200, let v = try? JSONDecoder().decode(R.self, from: data) else {
            return .failed("The request failed (\(code)).")
        }
        let set = Set(v.scopes)
        return .granted(read: set.contains("terminal:read"), operate: set.contains("terminal:operate"))
    }
}
