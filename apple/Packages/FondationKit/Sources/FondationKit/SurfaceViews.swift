import SwiftUI
import WebKit

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// ── 1. Diff Inspector Surface (Scope, Viewed Checkboxes, Inline Comments, Commit & Push) ──

public struct DiffInspectorView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public let onSendComment: (String) -> Void

    @State private var commentText = ""
    @State private var commitMessage = ""
    @State private var diffScope = "HEAD"

    public init(store: FondationStoreViewModel, onSendComment: @escaping (String) -> Void) {
        self.store = store
        self.onSendComment = onSendComment
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Top bar: Scope + Commit & Push
            HStack(spacing: 8) {
                Picker("Scope", selection: $diffScope) {
                    Text("Workspace (HEAD)").tag("HEAD")
                    Text("main").tag("main")
                }
                .labelsHidden()
                .frame(maxWidth: 150)
                .onChange(of: diffScope) { _, val in
                    if let tid = store.selectedThreadId {
                        Task { await store.refreshDiff(threadId: tid, baseRef: val) }
                    }
                }

                Spacer()

                if let pid = store.activeProject?.id {
                    Button {
                        Task { await store.gitPush(projectId: pid) }
                    } label: {
                        Label("Push", systemImage: "arrow.up.circle")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            // Push-hook BLAKE3 human approval banner (T3 security invariant)
            if let hook = store.pendingHookApproval {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Hook Git détecté : \(hook.hooks.joined(separator: ", "))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(FondationPalette.amber)
                    Text("Digest BLAKE3 : \(hook.digest.prefix(16))…")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Approuver et pousser") {
                            Task { await store.approvePushHooksAndRetry() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(FondationPalette.terracotta)
                        Button("Annuler") { store.pendingHookApproval = nil }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FondationPalette.amber.opacity(0.12))
            }

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if store.currentDiffs.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "checkmark.seal")
                                .font(.system(size: 20))
                                .foregroundStyle(.tertiary)
                            Text("Aucune modification non commitée.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 36)
                    } else {
                        ForEach(store.currentDiffs) { file in
                            let isViewed = store.viewedFiles.contains(file.path)
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 8) {
                                    Button {
                                        Task { await store.toggleFileViewed(filePath: file.path) }
                                    } label: {
                                        Image(systemName: isViewed ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 12))
                                            .foregroundStyle(isViewed ? FondationPalette.doneGreen : .secondary)
                                    }
                                    .buttonStyle(.plain)

                                    Text(file.path)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("+\(file.added)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(FondationPalette.doneGreen)
                                    Text("-\(file.removed)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(FondationPalette.diffRed)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(FondationPalette.surfaceCard(scheme))

                                if !isViewed {
                                    ForEach(file.hunks, id: \.header) { hunk in
                                        Text(hunk.header)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 3)

                                        ForEach(hunk.lines, id: \.self) { line in
                                            HStack(spacing: 6) {
                                                Text(line.kind == "add" ? "+" : (line.kind == "del" ? "-" : " "))
                                                    .frame(width: 12)
                                                Text(line.content)
                                                    .lineLimit(1)
                                                Spacer(minLength: 0)
                                            }
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(
                                                line.kind == "add" ? FondationPalette.doneGreen
                                                : (line.kind == "del" ? FondationPalette.diffRed : .primary)
                                            )
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                line.kind == "add" ? FondationPalette.doneGreen.opacity(0.1)
                                                : (line.kind == "del" ? FondationPalette.diffRed.opacity(0.1) : .clear)
                                            )
                                        }
                                    }

                                    HStack(spacing: 6) {
                                        TextField("Commenter \(file.path)…", text: $commentText)
                                            .textFieldStyle(.plain)
                                            .font(.system(size: 12))
                                        Button("Envoyer") {
                                            let msg = "Review on `\(file.path)`: \(commentText)"
                                            commentText = ""
                                            onSendComment(msg)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .tint(FondationPalette.terracotta)
                                        .disabled(commentText.trimmingCharacters(in: .whitespaces).isEmpty)
                                    }
                                    .padding(8)
                                }
                            }
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .padding(12)
            }

            if let pid = store.activeProject?.id, !store.currentDiffs.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    TextField("Message de commit…", text: $commitMessage)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    Button("Commit") {
                        let m = commitMessage
                        commitMessage = ""
                        Task { await store.gitCommit(projectId: pid, message: m) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(FondationPalette.terracotta)
                    .disabled(commitMessage.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(10)
            }
        }
    }
}

// ── 2. Files Explorer & Code Editor Surface ──

public struct FilesExplorerView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public let onQuoteToChat: (String) -> Void

    @State private var grepQuery = ""
    @State private var editedText = ""
    @State private var isEditing = false

    public init(store: FondationStoreViewModel, onQuoteToChat: @escaping (String) -> Void) {
        self.store = store
        self.onQuoteToChat = onQuoteToChat
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if !store.currentDirPath.isEmpty, let pid = store.activeProject?.id {
                    Button {
                        let parent = (store.currentDirPath as NSString).deletingLastPathComponent
                        Task { await store.loadFiles(projectId: pid, path: parent == "." ? "" : parent) }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.plain)
                }
                Text(store.currentDirPath.isEmpty ? "/" : "/\(store.currentDirPath)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if let pid = store.activeProject?.id {
                    Button {
                        Task { await store.loadFiles(projectId: pid, path: store.currentDirPath) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            HStack {
                TextField("Rechercher dans le code (git grep)…", text: $grepQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit {
                        if let pid = store.activeProject?.id {
                            Task { await store.searchProjectContents(projectId: pid, query: grepQuery) }
                        }
                    }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            Divider()

            if let file = store.selectedFileContent {
                VStack(spacing: 0) {
                    HStack {
                        Button {
                            store.selectedFileContent = nil
                            isEditing = false
                        } label: {
                            Label("Fichiers", systemImage: "chevron.left")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Text(file.path)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                        Spacer()
                        Button("Citer") {
                            onQuoteToChat("`@\(file.path)` ")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        if isEditing, let pid = store.activeProject?.id {
                            Button("Sauver") {
                                Task {
                                    await store.saveFile(projectId: pid, path: file.path, content: editedText)
                                    await store.readFile(projectId: pid, path: file.path)
                                    isEditing = false
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .tint(FondationPalette.terracotta)
                        } else if !file.isBinary {
                            Button("Éditer") {
                                editedText = file.content
                                isEditing = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(10)
                    Divider()

                    if file.isBinary {
                        Text("Fichier binaire (\(file.sizeBytes) octets)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if isEditing {
                        TextEditor(text: $editedText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .padding(6)
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(file.content)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !store.fileSearchHits.isEmpty {
                            Text("Résultats (\(store.fileSearchHits.count))")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.top, 6)
                            ForEach(store.fileSearchHits) { hit in
                                Button {
                                    if let pid = store.activeProject?.id {
                                        Task { await store.readFile(projectId: pid, path: hit.path) }
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(hit.path):\(hit.lineNumber)")
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        Text(hit.lineText)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                }
                                .buttonStyle(.plain)
                            }
                            Divider().padding(.vertical, 6)
                        }

                        ForEach(store.fileEntries) { entry in
                            Button {
                                guard let pid = store.activeProject?.id else { return }
                                Task {
                                    if entry.isDir {
                                        await store.loadFiles(projectId: pid, path: entry.path)
                                    } else {
                                        await store.readFile(projectId: pid, path: entry.path)
                                    }
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: entry.isDir ? "folder.fill" : "doc.text")
                                        .font(.system(size: 12))
                                        .foregroundStyle(entry.isDir ? FondationPalette.terracotta : .secondary)
                                        .frame(width: 16)
                                    Text(entry.name)
                                        .font(.system(size: 12.5))
                                        .lineLimit(1)
                                    Spacer()
                                    if !entry.isDir {
                                        Text("\(entry.sizeBytes) B")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .task(id: store.activeProject?.id) {
            if let pid = store.activeProject?.id {
                await store.loadFiles(projectId: pid, path: "")
            }
        }
    }
}

// ── 3. Real Interactive PTY Terminal Surface (bound to `fondation-pty` via WS DirtyRow) ──

public struct LiveTerminalView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    @State private var commandLine = ""

    private var terminalId: String {
        "term_\(store.activeProject?.id ?? "default")"
    }

    public init(store: FondationStoreViewModel) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle()
                    .fill(store.terminalSnapshots[terminalId] != nil ? FondationPalette.doneGreen : FondationPalette.amber)
                    .frame(width: 7, height: 7)
                Text("zsh · \(store.activeProject?.name ?? "local")")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Ctrl+C") {
                    Task { await store.writeTerminal(terminalId: terminalId, input: "\u{03}") }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                Button("Clear") {
                    Task { await store.clearTerminal(terminalId: terminalId) }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollView([.vertical, .horizontal]) {
                let lines = store.terminalSnapshots[terminalId]?.lines ?? ["Initialisation du PTY fondationd…"]
                VStack(alignment: .leading, spacing: 1.5) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                        Text(line.isEmpty ? " " : line)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color(red: 0.90, green: 0.90, blue: 0.88))
                            .textSelection(.enabled)
                            .id(idx)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(Color(red: 0.04, green: 0.04, blue: 0.038))

            Divider()

            HStack(spacing: 8) {
                Text("$")
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(FondationPalette.terracotta)
                TextField("Commande shell…", text: $commandLine)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit {
                        let cmd = commandLine
                        commandLine = ""
                        Task { await store.writeTerminal(terminalId: terminalId, input: cmd + "\n") }
                    }
                Button("Run") {
                    let cmd = commandLine
                    commandLine = ""
                    Task { await store.writeTerminal(terminalId: terminalId, input: cmd + "\n") }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(FondationPalette.terracotta)
            }
            .padding(10)
        }
        .task(id: terminalId) {
            let cwd = store.activeProject?.rootPath ?? FileManager.default.currentDirectoryPath
            await store.openTerminal(terminalId: terminalId, cwd: cwd)
        }
    }
}

// ── 4. Pull Requests & Issues Surface (Live GitHub via `gh`) ──

public struct PullRequestsSurfaceView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public let onStartThreadFromIssue: (IssueSummary) -> Void

    @State private var tab = 0
    @State private var reviewBody = ""

    public init(store: FondationStoreViewModel, onStartThreadFromIssue: @escaping (IssueSummary) -> Void) {
        self.store = store
        self.onStartThreadFromIssue = onStartThreadFromIssue
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $tab) {
                    Text("Pull Requests (\(store.pullRequests.count))").tag(0)
                    Text("Issues (\(store.issues.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if let pid = store.activeProject?.id {
                    Button {
                        Task { await store.refreshPullRequestsAndIssues(projectId: pid) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)

            Divider()

            if tab == 0 {
                if let detail = store.selectedPrDetail, let pid = store.activeProject?.id {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Button {
                                store.selectedPrDetail = nil
                            } label: {
                                Label("Toutes les PR", systemImage: "chevron.left")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.plain)

                            Text("#\(detail.summary.number) \(detail.summary.title)")
                                .font(.system(size: 14, weight: .semibold))
                            Text("\(detail.summary.headRef) → \(detail.summary.baseRef) · +\(detail.summary.additions) -\(detail.summary.deletions)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)

                            if !detail.checks.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("CI Checks").font(.system(size: 11.5, weight: .semibold))
                                    ForEach(detail.checks) { c in
                                        HStack {
                                            Image(systemName: c.conclusion == "SUCCESS" ? "checkmark.circle.fill"
                                                  : (c.conclusion == "FAILURE" ? "xmark.circle.fill" : "clock"))
                                                .foregroundStyle(c.conclusion == "SUCCESS" ? FondationPalette.doneGreen
                                                                 : (c.conclusion == "FAILURE" ? FondationPalette.diffRed : FondationPalette.amber))
                                            Text(c.name).font(.system(size: 12))
                                            Spacer()
                                            Text(c.conclusion ?? c.status)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .padding(10)
                                .background(FondationPalette.surfaceCard(scheme))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }

                            HStack(spacing: 8) {
                                Button("Approuver") {
                                    Task { await store.reviewPullRequest(projectId: pid, number: detail.summary.number, event: "approve", body: reviewBody.isEmpty ? "LGTM" : reviewBody) }
                                }
                                .buttonStyle(.bordered)
                                Button("Squash & Merge") {
                                    Task { await store.mergePullRequest(projectId: pid, number: detail.summary.number, method: "squash") }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(FondationPalette.terracotta)
                            }
                        }
                        .padding(12)
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            if store.pullRequests.isEmpty {
                                Text("Aucune PR ouverte (ou dépôt sans remote GitHub).")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .padding(16)
                            } else {
                                ForEach(store.pullRequests) { pr in
                                    Button {
                                        if let pid = store.activeProject?.id {
                                            Task { await store.loadPullRequestDetail(projectId: pid, number: pr.number) }
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack {
                                                Text("#\(pr.number)")
                                                    .font(.system(size: 11.5, design: .monospaced))
                                                    .foregroundStyle(FondationPalette.terracotta)
                                                Text(pr.title)
                                                    .font(.system(size: 12.5, weight: .medium))
                                                    .lineLimit(1)
                                            }
                                            HStack {
                                                Text("\(pr.author) · \(pr.headRef)")
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                Spacer()
                                                Text("+\(pr.additions) -\(pr.deletions)")
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(FondationPalette.doneGreen)
                                            }
                                        }
                                        .padding(10)
                                        .background(FondationPalette.surfaceCard(scheme))
                                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
                                        .clipShape(RoundedRectangle(cornerRadius: 9))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(12)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if store.issues.isEmpty {
                            Text("Aucune issue ouverte.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(16)
                        } else {
                            ForEach(store.issues) { issue in
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("#\(issue.number) \(issue.title)")
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(2)
                                        Text(issue.author)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Travailler") {
                                        onStartThreadFromIssue(issue)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                                .padding(10)
                                .background(FondationPalette.surfaceCard(scheme))
                                .overlay(RoundedRectangle(cornerRadius: 9).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .task(id: store.activeProject?.id) {
            if let pid = store.activeProject?.id {
                await store.refreshPullRequestsAndIssues(projectId: pid)
            }
        }
    }
}

// ── 5. Native WKWebView Browser Preview Surface ──

#if os(macOS)
struct ManagedWebView: NSViewRepresentable {
    let url: URL
    let reloadToken: UUID
    func makeNSView(context: Context) -> WKWebView {
        let wv = WKWebView()
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateNSView(_ nsView: WKWebView, context: Context) {
        if nsView.url != url {
            nsView.load(URLRequest(url: url))
        }
    }
}
#elseif os(iOS)
struct ManagedWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.url != url {
            uiView.load(URLRequest(url: url))
        }
    }
}
#endif

public struct BrowserPreviewView: View {
    @State private var urlInput = "http://localhost:3000"
    @State private var activeURL = URL(string: "http://localhost:3000")!
    @State private var reloadToken = UUID()
    @State private var mobileViewport = false

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                TextField("http://localhost:3000", text: $urlInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit { navigate() }
                Button {
                    mobileViewport.toggle()
                } label: {
                    Image(systemName: mobileViewport ? "iphone" : "laptopcomputer")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button {
                    navigate()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(10)

            Divider()

            GeometryReader { geo in
                HStack {
                    Spacer(minLength: 0)
                    ManagedWebView(url: activeURL, reloadToken: reloadToken)
                        .frame(width: mobileViewport ? min(390, geo.size.width) : geo.size.width)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func navigate() {
        var normalized = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.contains("://") { normalized = "http://" + normalized }
        if let u = URL(string: normalized) {
            activeURL = u
            reloadToken = UUID()
        }
    }
}

// ── 6. iOS Simulator / Device Surface ──

public struct DeviceSurfaceView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    @State private var screenshotData: Data?
    @State private var activeDeviceId: String?

    public init(store: FondationStoreViewModel) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Simulateurs iOS")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button {
                    Task { await store.refreshDevices() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }
            .padding(10)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let data = screenshotData {
                        #if os(macOS)
                        if let img = NSImage(data: data) {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 340)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .frame(maxWidth: .infinity)
                        }
                        #elseif os(iOS)
                        if let img = UIImage(data: data) {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 340)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .frame(maxWidth: .infinity)
                        }
                        #endif
                    }

                    ForEach(store.devices.prefix(12)) { dev in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dev.name).font(.system(size: 12.5, weight: .medium))
                                Text("\(dev.runtime) · \(dev.state)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(dev.state == "Booted" ? FondationPalette.doneGreen : .secondary)
                            }
                            Spacer()
                            if dev.state == "Booted" {
                                Button("Capture") {
                                    activeDeviceId = dev.id
                                    Task { screenshotData = await store.fetchDeviceScreenshot(dev.id) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .tint(FondationPalette.terracotta)
                            } else {
                                Button("Boot") {
                                    Task { await store.bootDevice(dev.id) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        .padding(10)
                        .background(FondationPalette.surfaceCard(scheme))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                }
                .padding(12)
            }
        }
        .task { await store.refreshDevices() }
    }
}

// ── 7. Independent Side Chat Surface ──

public struct SideChatView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    @State private var sidePrompt = ""

    public init(store: FondationStoreViewModel) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Side Chat")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Nouveau") {
                    if let pid = store.activeProject?.id {
                        Task {
                            _ = await store.createThread(
                                projectId: pid,
                                title: "Side Chat",
                                provider: store.settings?.defaultProviderInstanceId ?? "replay",
                                isSideChat: true
                            )
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(10)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let items = store.sideChatPage?.items {
                        ForEach(items) { item in
                            TurnItemRow(item: item, callbacks: TurnItemCallbacks())
                        }
                    } else {
                        Text("Posez une question rapide sans polluer le fil principal.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(14)
                    }
                }
                .padding(12)
            }

            Divider()

            HStack(spacing: 8) {
                TextField("Question parallèle…", text: $sidePrompt)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .onSubmit { send() }
                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(FondationPalette.terracotta)
                }
                .buttonStyle(.plain)
                .disabled(sidePrompt.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(10)
        }
    }

    private func send() {
        let msg = sidePrompt
        sidePrompt = ""
        Task {
            var tid = store.sideChatThreadId
            if tid == nil, let pid = store.activeProject?.id {
                tid = await store.createThread(
                    projectId: pid,
                    title: "Side Chat",
                    provider: store.settings?.defaultProviderInstanceId ?? "replay",
                    isSideChat: true
                )
            }
            if let tid {
                await store.sendTurn(text: msg, threadId: tid)
            }
        }
    }
}
