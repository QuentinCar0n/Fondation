import FondationKit
import SwiftUI
import UIKit

// Liens fil ↔ PR de T3 iOS :
// - use-open-thread-pull-requests.ts : la pastille PR d'une ligne de la liste ouvre la PR ; échec =
//   alerte "Unable to open PR" / "The pull request could not be opened.".
// - usePullRequestThreads.ts : ouvrir un fil depuis une PR (menu "Open thread") ; échec =
//   alerte "Couldn't open a thread" + cause, sinon "Try again.".

extension Notification.Name {
    /// userInfo : number (UInt64), projectId (String).
    static let mobileOpenThreadPR = Notification.Name("fondation.mobile.thread.openPR")
}

/// PR à ouvrir dans l'onglet PRs, posée par la liste des fils et lue par MobilePullRequestsTab.
@MainActor @Observable
final class MobilePRRouter {
    static let shared = MobilePRRouter()
    var pending: MobilePullRequest?
}

@MainActor
enum MobileThreadPRLinks {
    private static var top: UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.keyWindow?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }

    /// A failure alert. With `retry`, it offers Try again next to Cancel, so the user is never left
    /// with only OK after something did not happen.
    static func alert(_ title: String, _ message: String, retry: (@MainActor () -> Void)? = nil) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if let retry {
            a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            let again = UIAlertAction(title: "Try again", style: .default) { _ in MainActor.assumeIsolated { retry() } }
            a.addAction(again)
            a.preferredAction = again
        } else {
            a.addAction(UIAlertAction(title: "OK", style: .default))
        }
        top?.present(a, animated: true)
    }

    /// Cherche la PR (tous états) ; nil si l'hôte ne la connaît pas ou ne répond pas.
    static func findPullRequest(store: FondationStoreViewModel, number: UInt64, projectId: String?) async -> MobilePullRequest? {
        for state in ["open", "all"] {
            guard let list = try? await store.fetchMobilePullRequests(state: state, limit: 100) else { continue }
            if let pr = list.items.first(where: { $0.number == number && (projectId == nil || $0.projectId == projectId) }) {
                return pr
            }
        }
        return nil
    }

    /// Pastille PR d'un fil : ouvre la PR dans l'onglet PRs, sinon alerte T3.
    static func openPullRequest(store: FondationStoreViewModel, number: UInt64, projectId: String?,
                                onFound: @escaping @MainActor (MobilePullRequest) -> Void) {
        Task { @MainActor in
            if let pr = await findPullRequest(store: store, number: number, projectId: projectId) {
                onFound(pr)
            } else {
                alert("Unable to open PR", "The pull request could not be opened.")
            }
        }
    }

    /// Le fil existe-t-il encore sur l'hôte ? (404 = non ; autre échec = message de l'erreur).
    static func threadOpenFailure(store: FondationStoreViewModel, threadId: String) async -> String? {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)")
        do {
            let (_, resp) = try await DaemonClient.shared.data(from: url)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return "This thread no longer exists." }
            return (200..<300).contains(code) ? nil : "Try again."
        } catch {
            return FondationErrorText.describe(error).isEmpty ? "Try again." : FondationErrorText.describe(error)
        }
    }
}
