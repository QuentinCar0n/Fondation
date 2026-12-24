#if DEBUG
import FondationKit
import SwiftUI

/// Debug only, never in Release. `-FONDATION_SCREEN sheet:<name>` opens one of the sheets whose title
/// goes through `sheetTitle`, with sample data: most of them need a pull request, a second machine or an
/// approved account that the bench does not have. The bench looks at each title at the largest text
/// size (scenario TS3).
struct MobileSheetTitleProbe: View {
    static let prefix = "sheet:"

    @Bindable var store: FondationStoreViewModel
    let name: String
    @State private var shown = false

    private var thread: ThreadSummary? { store.selectedThread ?? store.shell?.activeThreads.first }

    var body: some View {
        MStyle.screen.ignoresSafeArea().sheet(isPresented: $shown) { sheet }
            // The system drops a sheet that has nothing in it or that opens while its page still slides in:
            // the chats are there first, then the page has the time to arrive.
            .task {
                while store.shell == nil { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(1))
                shown = true
            }
    }

    @ViewBuilder private var sheet: some View {
        switch name {
        case "handoff":
            if let thread { MobileThreadHandoffSheet(store: store, thread: thread) }
        case "move-chat":
            if let thread { MobileThreadWorkspaceSheet(store: store, thread: thread, mode: .project, currentFolder: nil) }
        case "without-project":
            if let thread { MobileThreadWorkspaceSheet(store: store, thread: thread, mode: .scratch, currentFolder: nil) }
        case "link-several":
            MobileScreensLinkSeveralSheet(store: store, machines: [], links: MobileScreensLinks())
        case "connect":
            MobileConnectOnboardingSheet(store: store)
        case "quote-source":
            if let choices = MobileThreadB2Quote.choices(for: "the build", in: "First the build ran. Then the build failed.") {
                MobileThreadB2QuoteSourceSheet(choices: choices) { _ in }
            }
        case "new-vm":
            MobileBotVMCreateSheet(store: store, host: BotVMHost(supported: true, maxCpu: 8, maxMemoryBytes: 32 << 30, defaultCpu: 4,
                                                                 defaultMemoryBytes: 8 << 30, defaultDiskBytes: 80 << 30, minDiskBytes: 40 << 30),
                                   onCreated: { _ in }, onDone: { shown = false })
        case "review-comment":
            MobilePRInlineCommentScreen(draft: MobilePRDraftComment(path: "Sources/App.swift", line: 12, body: "Rename this."),
                                        isNew: false, onSave: { _ in }, onDelete: {})
        case "claude-account":
            MobileSettingsClaudeAccountForm(store: store, existing: nil) {}
        case "bot-folder":
            MobileBotFolderPicker(base: store.baseURL) { _ in }
        case "issue-description":
            MobileIssueEditScreen(field: "description", initial: "Steps to reproduce") { _ in }
        case "branches":
            MobileGitBranchesSheet(store: store)
        default:
            SheetTitleSamples.view(name).environment(\.timelineStore, store)
        }
    }
}
#endif
