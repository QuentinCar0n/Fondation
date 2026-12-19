import FondationKit
import SwiftUI
import UIKit

// [threads-B2] T3 ThreadGitControls.tsx :
// - portée source-control:write absente : « Pull » et les actions Commit / Push / PR restent dans le menu, grisées,
//   avec l'indice « This connection cannot change source control. » (115-130) ;
// - « View PR » relit l'état Git à l'appui (openExistingPr) : PR fermée entre-temps -> « No open PR » /
//   « This branch does not have an open pull request. », au terme de la forge (MR pour GitLab, change request
//   pour Gerrit) ; échec d'ouverture -> « Unable to open PR » / « The pull request could not be opened. ».

@MainActor
enum MobileThreadB2Git {
    static func scoped(_ q: MobileGitLogic.Quick) -> MobileGitLogic.Quick {
        guard !MobileThreadB2Scopes.shared.canWriteSourceControl else { return q }
        switch q.kind {
        case .pull, .run:
            var out = q
            out.disabled = true
            out.hint = "This connection cannot change source control."
            return out
        default: return q
        }
    }

    /// Terme de la forge d'après l'adresse du dépôt (T3 changeRequestTermKind).
    static func term(_ store: FondationStoreViewModel) async -> MobileScreensThreadPRModel.Term {
        guard let pid = store.selectedThread?.projectId ?? store.activeProject?.id,
              let (d, r) = try? await DaemonClient.shared.data(from: store.baseURL.appendingPathComponent("api/projects/\(pid)/clone-source")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return .pull }
        return MobileScreensThreadPRModel.term(remote: (o["remote_url"] as? String) ?? "")
    }

    static func texts(_ t: MobileScreensThreadPRModel.Term) -> (none: String, noneDetail: String, fail: String, failDetail: String) {
        switch t {
        case .merge: ("No open MR", "This branch does not have an open merge request.",
                      "Unable to open MR", "The merge request could not be opened.")
        case .change: ("No open change request", "This branch does not have an open change request.",
                       "Unable to open change request", "The change request could not be opened.")
        case .pull: ("No open PR", "This branch does not have an open pull request.",
                     "Unable to open PR", "The pull request could not be opened.")
        }
    }

    static func openExistingPR(_ store: FondationStoreViewModel) {
        Task {
            if let pid = store.selectedThread?.projectId ?? store.activeProject?.id {
                await store.refreshPullRequestsAndIssues(projectId: pid)
            }
            let t = texts(await term(store))
            guard let pr = store.mobileGitState.openPR else {
                MobileThreadPRLinks.alert(t.none, t.noneDetail)
                return
            }
            guard let url = URL(string: pr.url) else { MobileThreadPRLinks.alert(t.fail, t.failDetail); return }
            UIApplication.shared.open(url) { ok in
                if !ok { MobileThreadPRLinks.alert(t.fail, t.failDetail) }
            }
        }
    }
}
