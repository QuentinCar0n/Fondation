import SwiftUI
import AppKit
import FondationKit

struct ActivityDetailHeader: View {
    @Environment(\.colorScheme) private var scheme
    var slots: ActivityHeaderSlots
    let title: String
    var crumb: ActivityBreadcrumb? // Breadcrumb of the open item, on the title line.
    var body: some View {
        HStack(spacing: 10) {
            slots.leading
            Text(title).textFont(14, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1)
            if let crumb { crumb.padding(.leading, 6) }
            Spacer(minLength: 0)
            slots.trailing
        }
        .padding(.leading, 20).padding(.trailing, 12)
        .frame(height: ALC.bar)
    }
}

/// "‹ Back to issues / [badge] Project" shown in the page header line of an open issue or pull request.
struct ActivityBreadcrumb: View {
    @Environment(\.colorScheme) private var scheme
    let backTitle: String
    let projectName: String
    var onBack: () -> Void
    /// Opens the repository on its host when set (pull requests).
    var onProject: (() -> Void)?
    var body: some View {
        HStack(spacing: 6) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").glyphFont(10, weight: .semibold)
                    Text(backTitle)
                }
                .textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("[", modifiers: .command)
            Text("/").textFont(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
            if let onProject {
                Button(action: onProject) { project }
                    .buttonStyle(.plain)
                    .help("Open repository on host")
                    .accessibilityLabel("Open repository on host")
            } else {
                project
            }
        }
        .lineLimit(1)
    }

    private var project: some View {
        HStack(spacing: 6) {
            ProjectBadge(name: projectName)
            Text(projectName).textFont(FStyle.small).foregroundStyle(AU.muted(scheme))
        }
    }
}

extension ActivityBreadcrumb {
    static func issue(_ item: AggregatedIssue, onBack: @escaping () -> Void) -> ActivityBreadcrumb {
        ActivityBreadcrumb(backTitle: "Back to issues", projectName: item.projectName, onBack: onBack)
    }

    static func pullRequest(_ item: AggregatedPullRequest, onBack: @escaping () -> Void) -> ActivityBreadcrumb {
        ActivityBreadcrumb(backTitle: "Back to pull requests", projectName: item.projectName, onBack: onBack,
                           onProject: PullRequestDetailPage.repoURL(item).map { u in { NSWorkspace.shared.open(u) } })
    }
}
