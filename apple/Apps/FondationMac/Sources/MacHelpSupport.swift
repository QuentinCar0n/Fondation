import AppKit
import FondationKit
import SwiftUI

// Help menu actions on the Mac: Fondation Help (topics from FondationKit HelpTopics), Report a
// Problem (Mail with a redacted diagnostics file) and Contact Support. Addresses come from
// FondationKit `FondationSupport`, the one place the owner fills in. Menu items post
// `help.open`, `help.report`, `help.contact` on `.fondationCommand`; the main window hands them
// here with its store.

@MainActor
final class MacSupportCenter {
    static let shared = MacSupportCenter()
    private var helpWindow: NSWindow?
    private var reporting = false

    /// Commands of the Help menu. Returns false for anything else.
    @discardableResult
    func handle(_ command: String, store: FondationStoreViewModel) -> Bool {
        switch command {
        case "help.open": showHelp(store: store)
        case "help.report": Task { await reportProblem(store: store) }
        case "help.contact": contactSupport()
        default: return false
        }
        return true
    }

    // MARK: Help window

    func showHelp(store: FondationStoreViewModel, topic: String? = nil) {
        if let w = helpWindow {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let view = MacHelpCenterView(initialTopic: topic) { [weak self] cmd in
            self?.handle(cmd, store: store)
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Fondation Help"
        w.isReleasedWhenClosed = false
        w.contentViewController = NSHostingController(rootView: view)
        w.setFrameAutosaveName("FondationHelpWindow")
        w.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.helpWindow = nil }
        }
        helpWindow = w
        w.makeKeyAndOrderFront(nil)
    }

    // MARK: Report a problem

    func reportProblem(store: FondationStoreViewModel) async {
        guard !reporting else { return }
        reporting = true
        defer { reporting = false }
        let report = await MacDiagnostics.build(store: store)
        let file: URL
        do {
            // The same zip as Settings > Diagnostics > Export diagnostics (DiagnosticsExport), plus the summary.
            file = try await report.makeZip(extra: await MacDiagnostics.logAttachments(store: store))
        } catch {
            ToastCenter.shared.show(.error, "Couldn't create the diagnostics file", description: error.localizedDescription)
            return
        }
        #if DEBUG
        // E2E bench (scenario A9): the report goes to this folder, never to Mail, Finder or the
        // browser of the Mac running the bench. Debug builds only.
        if let dir = ProcessInfo.processInfo.environment["FONDATION_REPORT_DIR"], !dir.isEmpty {
            let dest = URL(fileURLWithPath: dir).appendingPathComponent(file.lastPathComponent)
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: file, to: dest)
                ToastCenter.shared.show(.info, "Diagnostics file ready", description: dest.path)
            } catch {
                ToastCenter.shared.show(.error, "Couldn't create the diagnostics file", description: error.localizedDescription)
            }
            return
        }
        #endif
        let subject = FondationSupport.reportSubject(platform: "macOS", version: AppVersion.display)
        if FondationSupport.isEmailConfigured, let mail = NSSharingService(named: .composeEmail),
           mail.canPerform(withItems: [FondationSupport.reportBodyTemplate, file]) {
            mail.recipients = [FondationSupport.email]
            mail.subject = subject
            mail.perform(withItems: [FondationSupport.reportBodyTemplate, file])
            return
        }
        // No mail account, or no support address yet: show the file so it can be attached anywhere.
        NSWorkspace.shared.activateFileViewerSelecting([file])
        if FondationSupport.isSupportURLConfigured {
            NSWorkspace.shared.open(FondationSupport.supportURL)
            ToastCenter.shared.show(.info, "Diagnostics file ready",
                                    description: "Attach the file shown in Finder to your message on the support page.")
        } else if let mailto = FondationSupport.mailtoURL(subject: subject, body: FondationSupport.reportBodyTemplate) {
            NSWorkspace.shared.open(mailto)
            ToastCenter.shared.show(.info, "Diagnostics file ready", description: "Attach the file shown in Finder to the email.")
        } else {
            ToastCenter.shared.show(.info, "Diagnostics file ready",
                                    description: "The file is shown in Finder. Secrets and personal details were removed.")
        }
    }

    // MARK: Contact

    func contactSupport() {
        let subject = "Fondation support (macOS \(AppVersion.display))"
        if let mailto = FondationSupport.mailtoURL(subject: subject, body: "") {
            NSWorkspace.shared.open(mailto)
        } else if FondationSupport.isSupportURLConfigured {
            NSWorkspace.shared.open(FondationSupport.supportURL)
        } else {
            ToastCenter.shared.show(.info, "Support contact not set yet",
                                    description: "Use Help > Report a Problem to save a diagnostics file.")
        }
    }
}

// MARK: - Diagnostics

/// Builds the Mac summary: versions, the service (`fondationd`) health, agents. Logs come the
/// way "Export diagnostics" takes them (DiagnosticsSharingControls): the daemon's export when it
/// answers, the local log tails otherwise. DiagnosticsExport redacts everything in the zip.
enum MacDiagnostics {
    @MainActor
    static func build(store: FondationStoreViewModel) async -> SupportDiagnosticsReport {
        if store.isConnected {
            await store.refreshAdminData()
            await store.refreshProviders()
        }
        var r = SupportDiagnosticsReport(platform: "macOS")
        let os = ProcessInfo.processInfo.operatingSystemVersion
        r.add("App", pairs: [
            ("version", AppVersion.display),
            ("build", AppVersion.build),
            ("macOS", "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
            ("architecture", machine()),
            ("interface", UIMode.current.rawValue),
        ])
        r.add("Service", SupportDiagnosticsReport.daemonLines(connected: store.isConnected, report: store.diagnostics,
                                                             lastError: store.lastError)
              + ["port: \(store.baseURL.port.map(String.init) ?? "unknown")",
                 "projects: \(store.shell?.projects.count ?? 0)"])
        r.add("Agents", SupportDiagnosticsReport.providerLines(store.providers))
        return r
    }

    @MainActor
    static func logAttachments(store: FondationStoreViewModel) async -> [DiagnosticsExport.Attachment] {
        if store.isConnected, let daemon = await DiagnosticsExport.daemonAttachment(baseURL: store.baseURL) {
            return [daemon]
        }
        let dir = DaemonSupervisor.appDataDirectory
        return await Task.detached(priority: .userInitiated) { () -> [DiagnosticsExport.Attachment] in
            [DaemonLogRotation.fileName, "fondationd.err.log"].compactMap { name in
                DiagnosticsExport.tail(of: dir.appendingPathComponent(name)).map { .init(name: name, text: $0) }
            }
        }.value
    }

    private static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

// MARK: - Help window content

struct MacHelpCenterView: View {
    let initialTopic: String?
    let run: (String) -> Void
    @State private var selection: String?
    @Environment(\.openURL) private var openURL

    init(initialTopic: String?, run: @escaping (String) -> Void) {
        self.initialTopic = initialTopic
        self.run = run
        _selection = State(initialValue: initialTopic ?? HelpTopics.all.first?.id)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Topics") {
                    ForEach(HelpTopics.all) { t in
                        Label(t.title, systemImage: t.symbol).tag(t.id)
                            .accessibilityIdentifier("fd.help.topic.\(t.id)")
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
            .safeAreaInset(edge: .bottom) { footer }
        } detail: {
            if let t = HelpTopics.all.first(where: { $0.id == selection }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(t.title, systemImage: t.symbol).font(.title2.weight(.semibold))
                            .accessibilityIdentifier("fd.help.topicTitle")
                        ForEach(Array(t.paragraphs.enumerated()), id: \.offset) { _, p in
                            Text(Self.markdown(p)).font(.body).fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        if FondationSupport.isHelpURLConfigured {
                            Button("Read more online") { openURL(t.onlineURL) }.buttonStyle(.link)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 560, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                FEmptyState("Choose a topic", systemImage: "questionmark.circle")
            }
        }
        .frame(minWidth: 640, minHeight: 420)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            Button { NotificationCenter.default.post(name: .fondationCommand, object: "keybindingsSettings") } label: {
                Label("Keyboard Shortcuts", systemImage: "keyboard")
            }
            Button { NotificationCenter.default.post(name: .fondationCommand, object: "welcome") } label: {
                Label("Welcome guide", systemImage: "flag")
            }
            .accessibilityIdentifier("fd.help.welcome")
            Button { run("help.report") } label: { Label("Report a Problem…", systemImage: "exclamationmark.bubble") }
                .accessibilityIdentifier("fd.help.report")
            Button { run("help.contact") } label: { Label("Contact Support", systemImage: "envelope") }
                .accessibilityIdentifier("fd.help.contact")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.bottom, 10)
    }

    static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}
