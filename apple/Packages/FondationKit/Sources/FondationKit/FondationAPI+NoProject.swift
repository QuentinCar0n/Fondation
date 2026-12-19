import Foundation

// Threads sans projet (T3 `chat.newWithoutProject`, ⌥⌘N) : le daemon range ces threads dans un
// projet intégré caché, "No project", dont le dossier est un dossier de travail vide.

extension Project {
    /// Id du projet intégré qui porte les threads sans projet (crate fondation-remote, no_project.rs).
    public static let noProjectId = "prj_no_project"
    public var isNoProject: Bool { id == Project.noProjectId }
}

extension FondationStoreViewModel {
    /// Crée au besoin le projet intégré "No project" et renvoie son id (`POST /api/shell/no-project`).
    public func ensureNoProject() async -> String? {
        if shell?.projects.contains(where: \.isNoProject) == true { return Project.noProjectId }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/shell/no-project"))
        req.httpMethod = "POST"
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["project_id"] as? String else { return nil }
        await refreshShell()
        return id
    }
}

extension Notification.Name {
    /// Raccourci T3 "Terminal: New" (⌘N, terminalFocus) : ouvre un nouveau terminal dans la surface Terminal.
    public static let fondationTerminalNew = Notification.Name("fondation.terminal.new")
    /// T3 "Terminal: Split" (⌘D) / "Split Vertical" (⇧⌘D) / "Close" (⌘W) / "Next" / "Previous", tous `terminalFocus`.
    public static let fondationTerminalSplit = Notification.Name("fondation.terminal.split")
    public static let fondationTerminalSplitVertical = Notification.Name("fondation.terminal.splitVertical")
    public static let fondationTerminalClose = Notification.Name("fondation.terminal.close")
    public static let fondationTerminalNext = Notification.Name("fondation.terminal.next")
    public static let fondationTerminalPrevious = Notification.Name("fondation.terminal.previous")
}

/// Focus clavier du terminal (clause T3 `terminalFocus`). Le terminal est une vue SwiftUI focusable :
/// la classe du premier répondeur ne dit pas qu'il s'agit d'un terminal, d'où cet état explicite.
@MainActor
public enum TerminalFocus {
    public static var active = false
}

// Limite d'usage (T3 "Usage limit reached") : reprise automatique à la réinitialisation
// (crate fondation-remote, usage_limit.rs).
extension FondationStoreViewModel {
    /// `POST /api/shell/usage-limit/auto-resume` puis rafraîchit la sidebar. Renvoie false en cas d'échec.
    @discardableResult
    public func setAutoResume(threadId: String, _ on: Bool) async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/shell/usage-limit/auto-resume"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["thread_id": threadId, "auto_resume": on])
        guard let (_, resp) = try? await DaemonClient.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 204 else { return false }
        await refreshShell()
        return true
    }
}

/// Commande de raccourci T3 `terminal.*` vers la notification écoutée par `LiveTerminalView`.
public enum TerminalShortcuts {
    public static func name(_ command: String) -> Notification.Name {
        switch command {
        case "terminal.split": return .fondationTerminalSplit
        case "terminal.splitVertical": return .fondationTerminalSplitVertical
        case "terminal.close": return .fondationTerminalClose
        case "terminal.next": return .fondationTerminalNext
        case "terminal.previous": return .fondationTerminalPrevious
        default: return .fondationTerminalNew
        }
    }
}

// Force stop (T3 "Agent not responding to Stop" > "Force stop") : crate fondation-remote, force_stop.rs.
extension FondationStoreViewModel {
    /// `POST /api/shell/force-stop` : tue le processus du tour et termine le run. Renvoie false en cas d'échec.
    @discardableResult
    public func forceStop(threadId: String) async -> Bool {
        await forceStopOutcome(threadId: threadId) != nil
    }

    /// Same call, with T3's outcome: `stopped`, `releasing` (the process has not exited yet) or
    /// `shared` (other working threads use it, so it kept running). Nil on failure.
    public func forceStopOutcome(threadId: String) async -> ForceStopOutcome? {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/shell/force-stop"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["thread_id": threadId])
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, code == 200 || code == 204 else { return nil }
        await refreshShell()
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return ForceStopOutcome(
            outcome: obj?["outcome"] as? String ?? "stopped",
            sharedWithThreadIds: obj?["shared_with_thread_ids"] as? [String] ?? [])
    }
}

public struct ForceStopOutcome: Sendable, Equatable {
    public let outcome: String
    public let sharedWithThreadIds: [String]
    /// T3 ThreadDetailScreen alert for this outcome (title, message), nil for a clean stop.
    public var alert: (title: String, message: String?)? {
        switch outcome {
        case "releasing": return ("Turn stopped; the agent is still shutting down", nil)
        case "shared":
            let n = sharedWithThreadIds.count
            let msg = n == 0 ? "It is shared with other working threads. Stop those to free it."
                : n == 1 ? "It is shared with 1 working thread. Stop that thread to free it."
                : "It is shared with \(n) working threads. Stop those to free it."
            return ("Turn stopped; the agent process kept running", msg)
        default: return nil
        }
    }
}
