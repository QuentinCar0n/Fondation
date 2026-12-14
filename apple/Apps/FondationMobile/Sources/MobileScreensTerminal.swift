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
    @FocusState private var keyboard: Bool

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
                await bootstrap()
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
        } else if loading || terminalId == nil {
            VStack(spacing: 12) {
                ProgressView().tint(T3M.muted)
                Text("Opening terminal…").font(.system(size: 14)).foregroundStyle(T3M.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let tid = terminalId {
            VStack(spacing: 0) {
                surface(tid)
                if keyboard {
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

    private func surface(_ tid: String) -> some View {
        let lines = store.terminalSnapshots[tid]?.lines ?? []
        return ScrollViewReader { proxy in
            ScrollView([.vertical]) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { row, line in
                        Text(line.isEmpty ? " " : line)
                            .font(.system(size: fontSize, design: .monospaced))
                            .foregroundStyle(Color(white: 0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(row)
                    }
                    // NativeTerminalSurface.tsx (surface texte) : saisie "type and press return".
                    TextField("type and press return", text: $input)
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundStyle(Color(white: 0.92))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($keyboard)
                        .submitLabel(.return)
                        .onSubmit { send(input + "\r", to: tid); input = ""; keyboard = true }
                        .accessibilityLabel("type and press return")
                        .id("input")
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }
            .defaultScrollAnchor(.bottom)
            .accessibilityLabel("Terminal")
            .onChange(of: lines.count) { proxy.scrollTo("input", anchor: .bottom) }
        }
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
            Button {
                if let s = UIPasteboard.general.string, !s.isEmpty { send(s, to: tid) }
            } label: { Image(systemName: "doc.on.clipboard").frame(width: 44, height: 36) }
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
                            Text(["Ready", folderName].filter { !$0.isEmpty }.joined(separator: " · "))
                        } icon: { Image(systemName: s == terminalId ? "checkmark" : "apple.terminal") }
                    }
                }
                Button { Task { await openNew() } } label: {
                    Label {
                        Text("Open new terminal")
                        Text(folderName.isEmpty ? "Start another shell in this workspace" : "Start another shell in \(folderName)")
                    } icon: { Image(systemName: "plus") }
                }
            }
            if terminalId != nil {
                Section {
                    Button(role: .destructive) { confirmClose = true } label: { Label("Close terminal", systemImage: "trash") }
                }
            }
        } label: {
            Image(systemName: "apple.terminal").foregroundStyle(T3M.fg)
        }
        .accessibilityLabel("Terminal options")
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
        let existing = await listSessions()
        sessions = existing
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
        await store.openTerminal(terminalId: id, cwd: root, cols: 48, rows: 40)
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
