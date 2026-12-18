import FondationKit
import SwiftUI
import UniformTypeIdentifiers

// [threads-B1] T3 iOS new-task screens (NewTaskRouteScreen.tsx, NewTaskDraftRouteScreen.tsx,
// NewTaskDraftScreen.tsx, ProjectCloneBanner.tsx), the parts Fondation lacked:
// - incoming share (IncomingShareProvider): files opened in Fondation ("Open in" / Share to
//   Fondation, CFBundleDocumentTypes) and `fondation://share?text=` land in an inbox on this device.
//   "Choose project" becomes "Start a task" with "Choose a project for what you shared / the image you
//   shared / the file you shared / the <n> images you shared / the <n> files you shared". The chosen
//   project reserves the share; the draft imports it ("Wait for shared content to finish importing.")
//   or says "The shared content is no longer in the inbox. You can continue editing this task draft.".
//   Changing project releases the reservation: failure "Could not change project" / "The shared
//   content reservation could not be updated.". Moving the saved draft to another project fails with
//   "Could not change project" / "Saved drafts could not be loaded. Try again.".
// - "No project" / "Start without a project": the built-in project when the shell lists it, else
//   POST /api/shell/no-project; failure "Could not start without a project" (host unreachable, or the
//   host message, else "The folder for threads without a project could not be created.").
// - "No matching projects" / "Try a different project name or workspace path."; with no project at all
//   "No projects found" + "Add new project" + "Start without a project".
// - draft checks before sending: "Too many attachments" ("Remove attachments until there are at most
//   100."), "Too much context", "Attached thread unavailable" ("<title>" is on another machine...),
//   "Could not queue task" ("The task could not be saved to the outbox.").
// - draft setup reasons on the send button: "Wait for the project clone to finish.", "Starting the
//   thread…", "Choose a base branch before creating a worktree.", "Wait for shared content to finish importing.".
// - fallbacks with the "New thread" title: "Switching branch..." while "New thread on branch" checks the
//   branch out; no model: "Your draft is saved on this device. <env> has no model available. Install or
//   sign in to a provider there to choose one." or "... Connect to an environment to choose its first model.".
// - clone banner of a project cloned in the background (daemon project_clone.rs): "Cloning <name>" +
//   Cancel, "Failed to clone <name>" / "Cancelled cloning <name>" + Remove project / Retry; failures
//   "Failed to cancel clone", "Failed to retry clone", "Failed to remove project" (host message, else
//   "An error occurred.").
// Test hooks (DEBUG): FONDATION_TEST_INCOMING_SHARE=text|image|file|images:<n>|files:<n>|gone,
// FONDATION_TEST_SHARE_RELEASE_FAIL=1, FONDATION_TEST_DRAFT_RETARGET_FAIL=1, FONDATION_TEST_OUTBOX_SAVE_FAIL=1,
// FONDATION_TEST_DRAFT_ATTACHMENTS=<n>, FONDATION_TEST_DRAFT_CONTEXT=<n>,
// FONDATION_TEST_FOREIGN_THREAD=<title>|<environment id>, FONDATION_TEST_SHARE_IMPORT_SLOW=<seconds>.

enum MobileThreadB1Test {
    static func value(_ key: String) -> String? {
        #if DEBUG
        let v = UserDefaults.standard.string(forKey: key)
        return v?.isEmpty == false ? v : nil
        #else
        return nil
        #endif
    }
    static func on(_ key: String) -> Bool { value(key) == "1" }
}

// MARK: - Incoming share

struct MobileThreadB1SharedItem: Codable, Equatable {
    let name: String
    let isImage: Bool
    let path: String
}

struct MobileThreadB1Share: Codable, Identifiable, Equatable {
    let id: String
    var text: String
    var items: [MobileThreadB1SharedItem]
    /// Project the share is reserved for (T3 incomingShare.destination).
    var destination: String?

    /// T3 incomingShareSubtitle.
    var subtitle: String {
        if items.isEmpty { return "Choose a project for what you shared" }
        if items.count == 1 { return items[0].isImage ? "Choose a project for the image you shared" : "Choose a project for the file you shared" }
        return items.allSatisfy(\.isImage) ? "Choose a project for the \(items.count) images you shared"
            : "Choose a project for the \(items.count) files you shared"
    }
}

@MainActor @Observable
final class MobileThreadB1ShareInbox {
    static let shared = MobileThreadB1ShareInbox()
    /// Share being placed (Choose project shows "Start a task" while it is set).
    var current: MobileThreadB1Share?
    var importing = false
    /// Draft the share was last imported into (a draft imports it once).
    private(set) var importedFor: String?
    /// Draft whose share left the inbox before it could be imported.
    var unavailableFor: String?
    var failure: (title: String, message: String)?

    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("IncomingShares", isDirectory: true)
    }

    /// Files opened in Fondation (copied into the app's Inbox by the system) or a `fondation://share?text=` link.
    func receive(urls: [URL], text: String = "") -> Bool {
        let id = "shr_\(UUID().uuidString.prefix(10).lowercased())"
        let dir = Self.folder.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var items: [MobileThreadB1SharedItem] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let target = dir.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: target)
            guard (try? FileManager.default.copyItem(at: url, to: target)) != nil else { continue }
            let type = UTType(filenameExtension: url.pathExtension)
            items.append(.init(name: url.lastPathComponent, isImage: type?.conforms(to: .image) == true, path: target.path))
        }
        guard !items.isEmpty || !text.isEmpty else { return false }
        current = MobileThreadB1Share(id: id, text: text, items: items, destination: nil)
        return true
    }

    func handle(url: URL) -> Bool {
        if url.isFileURL { return receive(urls: [url]) }
        guard url.scheme == "fondation", url.host == "share",
              let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "text" })?.value
        else { return false }
        return receive(urls: [], text: text)
    }

    /// DEBUG launch hook: a share as the share sheet would leave it.
    func seedFromTestHook() {
        guard current == nil, let spec = MobileThreadB1Test.value("FONDATION_TEST_INCOMING_SHARE") else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("b1-share", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        func image(_ i: Int) -> URL {
            let u = tmp.appendingPathComponent("Shared\(i).png")
            let data = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { c in
                UIColor.systemOrange.setFill(); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }.pngData()
            try? data?.write(to: u)
            return u
        }
        func file(_ i: Int) -> URL {
            let u = tmp.appendingPathComponent("notes\(i).txt")
            try? "Shared notes \(i)".write(to: u, atomically: true, encoding: .utf8)
            return u
        }
        let parts = spec.split(separator: ":")
        let n = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
        switch parts[0] {
        case "text": _ = receive(urls: [], text: "Look at this shared link")
        case "image": _ = receive(urls: [image(1)])
        case "file": _ = receive(urls: [file(1)])
        case "images": _ = receive(urls: (1...max(n, 2)).map(image))
        case "files": _ = receive(urls: (1...max(n, 2)).map(file))
        case "gone": // the inbox copy disappears before the draft imports it
            _ = receive(urls: [file(1)])
            for item in current?.items ?? [] { try? FileManager.default.removeItem(atPath: item.path) }
        default: break
        }
    }

    /// Reserves the share for a project; a previous reservation is released first (T3 releaseShareReservation).
    func reserve(projectId: String) -> Bool {
        guard var s = current else { return true }
        if let d = s.destination, d != projectId {
            if MobileThreadB1Test.on("FONDATION_TEST_SHARE_RELEASE_FAIL") {
                failure = ("Could not change project", "The shared content reservation could not be updated.")
                return false
            }
        }
        if s.destination != projectId { importedFor = nil }
        s.destination = projectId
        current = s
        return true
    }

    /// Imports the reserved share into the draft of `projectId`: files upload as attachments.
    func importInto(projectId: String?, store: FondationStoreViewModel, existingCount: Int = 0,
                    onText: (String) -> Void, onAttachment: @escaping @MainActor (AssetRef) -> Void) async {
        guard let s = current, let projectId, s.destination == projectId, importedFor != projectId else { return }
        let missing = s.items.contains { !FileManager.default.fileExists(atPath: $0.path) }
        if missing {
            unavailableFor = projectId
            current = nil
            return
        }
        importing = true
        if let secs = MobileThreadB1Test.value("FONDATION_TEST_SHARE_IMPORT_SLOW").flatMap(Double.init) {
            try? await Task.sleep(for: .seconds(secs))
        }
        if !s.text.isEmpty { onText(s.text) }
        // Tri T3 (incoming-share-model) : taille inconnue, vide, type ou taille refusés ; avis sous le composer.
        let mimes = s.items.map { UTType(filenameExtension: ($0.name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream" }
        let sizes = s.items.map { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int) ?? nil }
        let verdict = IncomingShareIntake.evaluate(zip(s.items, zip(mimes, sizes)).map { .init(name: $0.name, mime: $1.0, bytes: $1.1) })
        var warnings = verdict.warnings
        // [w4] T3 incomingShareImport : au-delà de la limite du brouillon, les fichiers partagés restent dehors.
        let room = max(0, AttachmentLimits.maxCount - existingCount)
        let skipped = max(0, verdict.accepted.count - room)
        for i in verdict.accepted.prefix(room) {
            let item = s.items[i]
            guard let data = FileManager.default.contents(atPath: item.path) else {
                warnings.append(.unreadable(name: item.name)); continue
            }
            var file = MobileIncomingFile(filename: item.name, mime: mimes[i], data: data)
            if file.isImage { file = await MobileAttachmentIntake.normalize([file]).first ?? file }
            if let ref = await store.uploadAttachment(filename: file.filename, mime: file.mime, data: file.data) { onAttachment(ref) }
        }
        let skippedLine: String? = skipped == 0 ? nil : skipped == 1
            ? "1 shared file was skipped because this draft reached the attachment limit."
            : "\(skipped) shared files were skipped because this draft reached the attachment limit."
        let notice = [IncomingShareIntake.message(warnings), skippedLine].compactMap { $0 }.joined(separator: "\n")
        MobileAttachmentMedia.shared.show(notice: notice.isEmpty ? nil : notice)
        importing = false
        importedFor = projectId
    }

    /// The thread started from the share: it leaves the inbox.
    func consume(projectId: String) {
        guard let s = current, s.destination == projectId else { return }
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(s.id))
        current = nil
        importedFor = nil
    }
}

// MARK: - Choose project helpers

enum MobileThreadB1Projects {
    /// T3 startScratch (projectEnvironment.openScratch).
    ///
    /// The built-in "No project" project is permanent once the host created it: when the shell
    /// (fresh or cached) already lists it, its id is all the draft needs, without a request. The
    /// request is only for a host that never made one, and a request that cannot reach the host
    /// (tunnel still reconnecting, app just back in the foreground) is retried once, then reported
    /// as a connection problem instead of a folder problem.
    @MainActor static func startWithoutProject(store: FondationStoreViewModel) async -> Result<String, MobileThreadB1Failure> {
        if store.shell?.projects.contains(where: \.isNoProject) == true { return .success(noProjectId) }
        let title = "Could not start without a project"
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/shell/no-project"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        struct NoProject: Decodable { let project_id: String }
        var answer = try? await DaemonClient.shared.data(for: req)
        if answer == nil {
            try? await Task.sleep(for: .milliseconds(1500))
            answer = try? await DaemonClient.shared.data(for: req)
        }
        guard let (data, resp) = answer, let http = resp as? HTTPURLResponse else {
            return .failure(.init(title: title, message: "\(msHostLabel(store)) could not be reached. Check that it is online, then try again."))
        }
        guard http.statusCode == 200, let np = try? JSONDecoder().decode(NoProject.self, from: data) else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure(.init(title: title, message: text.isEmpty
                ? "The folder for threads without a project could not be created (HTTP \(http.statusCode))." : text))
        }
        await store.refreshShell()
        return .success(np.project_id)
    }

    static let noProjectId = "prj_no_project"
}

struct MobileThreadB1Failure: Error, Identifiable, Equatable {
    var id: String { title + message }
    let title: String
    let message: String
}

/// "No projects found" card with "Add new project" and "Start without a project".
struct MobileThreadB1NoProjectsCard: View {
    let canStartScratch: Bool
    let onAdd: () -> Void
    let onScratch: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text("No projects found").font(.scaled(18, weight: .bold)).foregroundStyle(T3M.fg)
            Text("The connected environment did not report any projects.")
                .font(.scaled(14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            Button(action: onAdd) {
                Text("Add new project").font(.scaled(16, weight: .semibold)).foregroundStyle(T3M.inverseFg)
                    .padding(.horizontal, 20).frame(height: 44).background(T3M.fg, in: Capsule())
            }
            .buttonStyle(.plain).padding(.top, 4)
            .accessibilityIdentifier("fd.empty.addProject") // E2E contract
            if canStartScratch {
                Button(action: onScratch) {
                    Text("Start without a project").font(.scaled(16, weight: .semibold)).foregroundStyle(T3M.fg)
                        .padding(.horizontal, 20).frame(height: 44).background(T3M.chipStrong, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 32).padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
    }
}

struct MobileThreadB1NoMatchingProjects: View {
    var body: some View {
        VStack(spacing: 8) {
            Text("No matching projects").font(.scaled(18, weight: .bold)).foregroundStyle(T3M.fg)
            Text("Try a different project name or workspace path.")
                .font(.scaled(14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
        }
        .padding(.vertical, 32).padding(.horizontal, 24).frame(maxWidth: .infinity)
    }
}

// MARK: - Draft checks

enum MobileThreadB1Draft {
    static let maxAttachments = 100
    static let maxContextRecords = 200

    /// T3 NewTaskDraftScreen send checks, in order.
    static func sendBlock(attachments: Int, context: [ComposerContextRecord.Reference], environmentId: String?,
                          environmentLabel: (String) -> String?) -> MobileThreadB1Failure? {
        if attachments > maxAttachments {
            return .init(title: "Too many attachments", message: "Remove attachments until there are at most \(maxAttachments).")
        }
        if context.count > maxContextRecords {
            return .init(title: "Too much context", message: "Remove context items until there are at most \(maxContextRecords).")
        }
        if context.contains(where: { $0.record?.isUnsupported == true && $0.record?.payload == nil }) {
            return .init(title: "Too much context", message: "This draft has too much context to send. Remove some context items and try again.")
        }
        if let env = environmentId,
           let t = context.compactMap(\.record).first(where: { $0.kind == "thread" && ($0.environmentId ?? env) != env }) {
            let title = t.title ?? "Thread"
            if let owner = t.environmentId.flatMap(environmentLabel) {
                return .init(title: "Attached thread unavailable",
                             message: "\"\(title)\" is on another machine. Switch back to \(owner) or remove it from the draft.")
            }
            return .init(title: "Attached thread unavailable",
                         message: "\"\(title)\" is on another machine. Switch back to its machine or remove it from the draft.")
        }
        return nil
    }

    /// T3 setupBlockReason (shown on the send button while it holds the send).
    @MainActor
    static func setupBlockReason(store: FondationStoreViewModel, projectId: String?, submitting: Bool) -> String? {
        if MobileThreadB1ShareInbox.shared.importing { return "Wait for shared content to finish importing." }
        if let pid = projectId, MobileThreadB1Clone.shared.blocks(pid) { return "Wait for the project clone to finish." }
        if submitting { return "Starting the thread…" }
        let ctx = MobileDraftContext.shared
        if ctx.worktree, projectId != nil, store.gitStatus != nil,
           ctx.branch == nil, !store.gitRefs.contains(where: { $0.isCurrent && !$0.isRemote }) {
            return "Choose a base branch before creating a worktree."
        }
        return nil
    }

    /// DEBUG hooks: attachments and context the draft starts with.
    static func testAttachments() -> [AssetRef] {
        guard let n = MobileThreadB1Test.value("FONDATION_TEST_DRAFT_ATTACHMENTS").flatMap(Int.init), n > 0 else { return [] }
        let json = "[" + (1...n).map { "{\"hash_blake3\":\"b1test\($0)\",\"filename\":\"file\($0).txt\",\"mime\":\"text/plain\",\"size_bytes\":4}" }.joined(separator: ",") + "]"
        return (try? JSONDecoder().decode([AssetRef].self, from: Data(json.utf8))) ?? []
    }

    static func testContext() -> [ComposerContextRecord.Reference] {
        var out: [ComposerContextRecord.Reference] = []
        if let n = MobileThreadB1Test.value("FONDATION_TEST_DRAFT_CONTEXT").flatMap(Int.init), n > 0 {
            for i in 1...n {
                var r = ComposerContextRecord(kind: "skill")
                r.name = "skill\(i)"
                out.append(.init(contextId: r.contextId, record: r))
            }
        }
        if let spec = MobileThreadB1Test.value("FONDATION_TEST_FOREIGN_THREAD") {
            let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
            var r = ComposerContextRecord(kind: "thread")
            r.title = parts.first
            r.environmentId = parts.count > 1 ? parts[1] : "env_elsewhere"
            r.threadId = "thr_elsewhere"
            out.append(.init(contextId: r.contextId, record: r))
        }
        return out
    }
}

// MARK: - Background clone

struct MobileThreadB1CloneStatus: Decodable, Equatable {
    let phase: String
    let message: String?
}

@MainActor @Observable
final class MobileThreadB1Clone {
    static let shared = MobileThreadB1Clone()
    var status: [String: MobileThreadB1CloneStatus] = [:]

    func blocks(_ projectId: String) -> Bool {
        guard let s = status[projectId] else { return false }
        return s.phase != "done"
    }

    func refresh(_ store: FondationStoreViewModel, projectId: String) async {
        let url = store.baseURL.appendingPathComponent("api/projects/\(projectId)/clone")
        guard let (d, r) = try? await DaemonClient.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 else { return }
        status[projectId] = try? JSONDecoder().decode(MobileThreadB1CloneStatus?.self, from: d) ?? nil
    }

    /// POST; nil on success, else the host's message (or nil text when it gave none).
    func post(_ store: FondationStoreViewModel, _ path: String) async -> String?? {
        var req = URLRequest(url: store.baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), let http = r as? HTTPURLResponse else { return .some(nil) }
        if (200..<300).contains(http.statusCode) { return nil }
        let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .some(text.isEmpty ? nil : text)
    }
}

/// T3 ProjectCloneBanner over the draft controls.
struct MobileThreadB1CloneBanner: View {
    @Bindable var store: FondationStoreViewModel
    let project: Project
    var onRemoved: () -> Void
    private var clone = MobileThreadB1Clone.shared
    @State private var failure: MobileThreadB1Failure?

    init(store: FondationStoreViewModel, project: Project, onRemoved: @escaping () -> Void) {
        self.store = store
        self.project = project
        self.onRemoved = onRemoved
    }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0) // keeps the view alive so the polling task runs
            if let s = clone.status[project.id], s.phase != "done" {
                if s.phase == "cloning" {
                    HStack(spacing: 12) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Cloning \(project.name)").font(.scaled(14, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                            Text("Receiving objects").font(.scaled(12)).foregroundStyle(T3M.muted).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        action("Cancel") { await run("Failed to cancel clone", "api/projects/\(project.id)/clone/cancel") }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(T3M.chip, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(T3M.border, lineWidth: 1))
                } else {
                    let cancelled = s.phase == "cancelled"
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cancelled ? "Cancelled cloning \(project.name)" : "Failed to clone \(project.name)")
                            .font(.scaled(14, weight: .medium)).foregroundStyle(cancelled ? T3M.warning : T3M.danger).lineLimit(1)
                        if let m = s.message, !cancelled {
                            Text(m).font(.scaled(12)).foregroundStyle(T3M.danger).lineLimit(3)
                        }
                        HStack(spacing: 8) {
                            Spacer()
                            action("Remove project") { await remove() }
                            action("Retry") { await run("Failed to retry clone", "api/projects/\(project.id)/clone/retry") }
                        }
                        .padding(.top, 8)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background((cancelled ? T3M.warning : T3M.danger).opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
        .task(id: project.id) {
            while !Task.isCancelled {
                await clone.refresh(store, projectId: project.id)
                if clone.status[project.id]?.phase != "cloning" { try? await Task.sleep(for: .seconds(2)) }
                else { try? await Task.sleep(for: .seconds(0.7)) }
            }
        }
        .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure?.message ?? "") }
    }

    private func action(_ label: String, _ run: @escaping () async -> Void) -> some View {
        Button { Task { await run() } } label: {
            Text(label).font(.scaled(14, weight: .semibold)).foregroundStyle(T3M.fg)
                .padding(.horizontal, 12).frame(height: 32).background(T3M.chipStrong, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func run(_ title: String, _ path: String) async {
        if let err = await clone.post(store, path) {
            failure = .init(title: title, message: err ?? "An error occurred.")
        }
        await clone.refresh(store, projectId: project.id)
    }

    private func remove() async {
        let code = await store.deleteProject(project.id)
        if !(200..<300).contains(code) || store.shell?.projects.contains(where: { $0.id == project.id }) == true {
            failure = .init(title: "Failed to remove project",
                            message: code == 403 ? "This connection cannot change projects in \(store.shell?.environment.name ?? "this environment")." : "An error occurred.")
            return
        }
        clone.status[project.id] = nil
        onRemoved()
    }
}

// MARK: - Draft fallbacks ("New thread")

/// T3 NewTaskDraftRouteScreen "Switching branch..." while the branch of "New thread on branch" is checked out.
struct MobileThreadB1SwitchingBranch: View {
    var body: some View {
        VStack {
            Spacer()
            Text("Switching branch...").font(.scaled(16)).foregroundStyle(T3M.fg)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

/// T3 NewTaskDraftScreen without a model: the draft stays on the device.
struct MobileThreadB1NoModelDraft: View {
    @Bindable var store: FondationStoreViewModel
    @Binding var text: String

    private var label: String {
        (store.isConnected ? store.shell?.environment.name : nil)
            ?? MobileEnvironmentStore.shared.saved.first { $0.url == store.baseURL.absoluteString }?.label
            ?? "Environment"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Spacer()
            MobileScreensEnvironmentChip(store: store)
            Group {
                if store.isConnected && store.shell != nil {
                    Text("Your draft is saved on this device. \(label) has no model available. Install or sign in to a provider there to choose one.")
                } else {
                    Text("Your draft is saved on this device. Connect to an environment to choose its first model.")
                }
            }
            .font(.scaled(15)).foregroundStyle(T3M.muted)
            TextField("Ask anything", text: $text, axis: .vertical)
                .font(.scaled(16)).foregroundStyle(T3M.fg)
                .lineLimit(3...8)
                .padding(12)
                .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 18))
                .accessibilityLabel("Ask anything")
        }
        .padding(16)
    }

    /// T3 `!flow.selectedModel`: no provider offers a model to choose.
    static func applies(_ store: FondationStoreViewModel) -> Bool {
        // Liste vide = fournisseurs pas encore lus (lancement à froid sur New chat) : pas d'écran « no model ».
        !store.providers.isEmpty && !store.providers.contains { $0.available && ($0.defaultModel != nil || !$0.models.isEmpty) }
    }
}

/// Branch checkout that "New thread on branch" asks the draft to run first.
@MainActor @Observable
final class MobileThreadB1BranchCheckout {
    static let shared = MobileThreadB1BranchCheckout()
    var pending: (projectId: String, branch: String)?
    /// Draft that keeps the checked-out branch when its context row appears.
    var keepBranchFor: String?
    var running = false
    var failure: String?

    func run(store: FondationStoreViewModel, projectId: String) async {
        guard let p = pending, p.projectId == projectId, !running else { return }
        running = true
        if let s = MobileThreadB1Test.value("FONDATION_TEST_CHECKOUT_SLOW").flatMap(Double.init) { try? await Task.sleep(for: .seconds(s)) }
        do {
            try await MobileGitRunner.switchBranch(store, projectId: projectId, name: p.branch)
            MobileDraftContext.shared.worktree = false
            MobileDraftContext.shared.branch = p.branch
            keepBranchFor = projectId
            await store.refreshGit(projectId: projectId)
        } catch {
            let msg = FondationErrorText.describe(error)
            failure = msg.isEmpty || msg == "The host did not answer." ? "The branch could not be checked out." : msg
        }
        pending = nil
        running = false
    }
}
