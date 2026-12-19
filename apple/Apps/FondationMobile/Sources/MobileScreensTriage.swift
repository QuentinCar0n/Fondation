import SwiftUI
import UIKit
import FondationKit

// [ios-screens] Triage (T3 features/triage/useStartTriage.ts, usePrepareTriage.ts, triageTarget.ts).
// Le démon annonce `triage` dans environment.capabilities ; la palette montre "Triage an issue · On <machine>".
// Lancement : projet "No project" (POST /api/shell/no-project), session (POST /api/triage/prepare), puis
// brouillon de fil sans projet avec le texte qui lie triage-playbook.md. Un échec ouvre l'alerte
// "Could not start triage" avec Copy command / OK ; la commande terminal est `fondationd triage`.
@MainActor
enum MobileScreensTriage {
    static let cliCommand = "fondationd triage"
    private static var pendingDraft: (projectId: String, text: String)?

    /// Texte du brouillon de triage pour ce projet, rendu une seule fois.
    static func takeDraft(projectId: String?) -> String? {
        guard let d = pendingDraft, d.projectId == projectId else { return nil }
        pendingDraft = nil
        return d.text
    }

    static func supported(_ store: FondationStoreViewModel) -> Bool {
        store.isConnected && store.shell?.environment.capabilities?.contains("triage") == true
    }

    private struct NoProject: Decodable { let project_id: String }
    private struct Prepared: Decodable { let prompt: String }

    /// POST JSON ; renvoie le corps ou le message d'erreur du démon (nil si vide).
    private static func post(_ store: FondationStoreViewModel, _ path: String, _ body: [String: Any]) async -> Result<Data, MessageError> {
        var req = URLRequest(url: store.baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await DaemonClient.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) { return .success(data) }
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(MessageError(message: text?.isEmpty == false ? text : nil))
        } catch {
            return .failure(MessageError(message: FondationErrorText.describe(error)))
        }
    }

    struct MessageError: Error { let message: String? }

    private static var top: UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.keyWindow?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }

    static func start(store: FondationStoreViewModel) async {
        let scratch = await post(store, "api/shell/no-project", [:])
        guard case .success(let sdata) = scratch, let np = try? JSONDecoder().decode(NoProject.self, from: sdata) else {
            if case .failure(let e) = scratch { fail(e.message ?? "This machine cannot start threads without a project.") }
            else { fail("This machine cannot start threads without a project.") }
            return
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let client: [String: Any] = ["label": "Fondation iOS", "version": version, "platform": "ios"]
        let prepared = await post(store, "api/triage/prepare", ["client": client])
        guard case .success(let pdata) = prepared, let p = try? JSONDecoder().decode(Prepared.self, from: pdata) else {
            if case .failure(let e) = prepared { fail(e.message ?? "The server could not prepare it.") }
            else { fail("The server could not prepare it.") }
            return
        }
        await store.refreshShell()
        // Brouillon sans projet, texte du prompt dans le composer (même chemin que les agents PR : rien n'est envoyé).
        pendingDraft = (np.project_id, p.prompt)
        NotificationCenter.default.post(name: .mobilePRStartThread, object: nil,
                                        userInfo: ["projectId": np.project_id, "text": ""])
    }

    static func fail(_ message: String) {
        let a = UIAlertController(title: "Could not start triage",
                                  message: "\(message) Run \(cliCommand) in a terminal on that machine instead.",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Copy command", style: .default) { _ in
            UIPasteboard.general.string = cliCommand
            // Réglage de test FONDATION_TRIAGE_COPY_FAIL : simule un presse-papiers refusé (alerte de secours).
            if UIPasteboard.general.string != cliCommand || UserDefaults.standard.bool(forKey: "FONDATION_TRIAGE_COPY_FAIL") {
                let b = UIAlertController(title: "Could not copy", message: "Type \(cliCommand) instead.", preferredStyle: .alert)
                b.addAction(UIAlertAction(title: "OK", style: .cancel))
                top?.present(b, animated: true)
            }
        })
        a.addAction(UIAlertAction(title: "OK", style: .cancel))
        top?.present(a, animated: true)
    }
}
