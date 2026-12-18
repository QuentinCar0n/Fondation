import SwiftUI
import FondationKit

/// Settings > Appearance > Composer context: in an open thread, a row under the composer keeps
/// the thread's workspace (Local or its worktree folder) and branch in view, like the row under
/// the new-thread composer. The thread's workspace is fixed once it starts, so the row only shows it.
struct ComposerContextRow: View {
    let thread: ThreadSummary

    private var worktreeName: String? {
        guard let path = thread.worktreePath, !path.isEmpty else { return nil }
        return (path as NSString).lastPathComponent
    }

    var body: some View {
        HStack(spacing: 4) {
            ComposerFooterLabel(icon: worktreeName == nil ? .folder : .folderGit,
                                text: worktreeName.map { "Worktree \($0)" } ?? "Local")
                .help(thread.worktreePath ?? "This thread works in the project folder")
            Spacer(minLength: 4)
            if let branch = thread.branch, !branch.isEmpty {
                ComposerFooterLabel(icon: .branch, text: branch)
                    .help("Branch: \(branch)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .frame(height: 30)
        .accessibilityElement(children: .combine)
    }
}
