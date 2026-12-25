import SwiftUI
import FondationKit

/// État partagé du titre de la page Pull requests : l'app remplace le fil d'Ariane "Pull requests"
/// par la portée compacte ("Pull request scope" : titre, Filter by state, Filter by involvement)
/// dès que l'en-tête de la liste n'est plus visible.
@MainActor @Observable
final class PullRequestScopeState {
    static let shared = PullRequestScopeState()
    var compact = false
}

/// Titre de la colonne pour les pages principales (Pull requests, Issues, Workflows).
struct MainPageTitle: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let isPullRequests: Bool
    @AppStorage("activity.pr.state") private var state = "open"
    @AppStorage("activity.pr.involvement") private var involvement = "all"

    var body: some View {
        if isPullRequests && PullRequestScopeState.shared.compact {
            HStack(spacing: 6) {
                Text(title)
                    .textFont(14, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
                    .lineLimit(1)
                Text("/").textFont(13).foregroundStyle(FStyle.textDim(scheme))
                Picker("Filter by state", selection: $state) {
                    Group {
                        Text("Open").tag("open")
                        Text("Closed").tag("closed")
                        Text("Merged").tag("merged")
                        Text("All").tag("all")
                    }
                    .controlText()
                }
                .labelsHidden().fixedSize()
                .accessibilityLabel("Filter by state")
                Picker("Filter by involvement", selection: $involvement) {
                    Group {
                        Text("All").tag("all")
                        Text("Reviewing").tag("reviewing")
                        Text("Authored").tag("authored")
                    }
                    .controlText()
                }
                .labelsHidden().fixedSize()
                .accessibilityLabel("Filter by involvement")
            }
            .controlSize(.small)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Pull request scope")
        } else {
            Text(title)
                .textFont(14, weight: .medium)
                .foregroundStyle(FStyle.fg(scheme))
                .lineLimit(1)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(isPullRequests ? "Pull requests breadcrumb" : "")
        }
    }
}
