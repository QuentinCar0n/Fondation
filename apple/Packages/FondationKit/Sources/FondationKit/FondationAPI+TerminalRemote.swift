import Foundation

// [chat-ui] Terminal distant depuis l'iPhone (à travers le tunnel Fondation Connect comme en local) :
// redimensionnement de la grille à la taille de l'écran et relecture de l'état au retour au premier plan.
// Routes du démon : POST /api/terminals/{id}/resize, GET /api/terminals/{id}/snapshot.

extension FondationStoreViewModel {
    /// Taille de la grille du PTY (colonnes, lignes). Le démon renvoie ensuite des `terminal_grid_diff`.
    public func resizeTerminal(terminalId: String, cols: UInt16, rows: UInt16) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/terminals/\(terminalId)/resize"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["cols": Int(cols), "rows": Int(rows)])
        _ = try? await session.data(for: req)
    }

    /// Relit l'écran complet du terminal (après une coupure du flux ou un retour au premier plan).
    /// Renvoie false si le démon ne connaît plus ce terminal.
    @discardableResult
    public func refreshTerminalSnapshot(terminalId: String) async -> Bool {
        let url = baseURL.appendingPathComponent("api/terminals/\(terminalId)/snapshot")
        guard let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let snap = try? JSONDecoder().decode(TerminalSnapshot.self, from: data) else { return false }
        terminalSnapshots[terminalId] = snap
        return true
    }
}

/// État d'un terminal ouvert sur le démon (T3 `TerminalMenuSession.status`, `GET /api/terminals/status`).
public struct TerminalSessionStatus: Decodable, Sendable, Equatable {
    public let terminalId: String
    /// `starting`, `running`, `exited`, `error` (le démon) ; `closed` côté client pour un terminal disparu.
    public let status: String
    public let hasRunningSubprocess: Bool
    public let exitCode: Int?

    public init(terminalId: String, status: String, hasRunningSubprocess: Bool = false, exitCode: Int? = nil) {
        self.terminalId = terminalId
        self.status = status
        self.hasRunningSubprocess = hasRunningSubprocess
        self.exitCode = exitCode
    }

    /// Libellé T3 `getTerminalStatusLabel` (terminalMenu.ts).
    public var label: String {
        switch status {
        case "running": return hasRunningSubprocess ? "Task running" : "Ready"
        case "starting": return "Starting"
        case "exited": return "Exited"
        case "error": return "Error"
        default: return "Not started"
        }
    }

    public var isRunning: Bool { status == "running" || status == "starting" }
}

public enum TerminalStatusFetchError: Error, Sendable, Equatable {
    /// 403 : la connexion n'a ni `terminal:read` ni `terminal:operate`.
    case forbidden(String)
    /// Réseau ou réponse illisible : message affichable.
    case failed(String)
}

extension FondationStoreViewModel {
    /// `GET /api/terminals/status` : état de chaque terminal ouvert. Un démon plus ancien (404) répond
    /// par la simple liste d'ids, lue comme des terminaux prêts.
    public func fetchTerminalStatuses() async -> Result<[TerminalSessionStatus], TerminalStatusFetchError> {
        struct Payload: Decodable { let terminals: [TerminalSessionStatus] }
        let url = baseURL.appendingPathComponent("api/terminals/status")
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(from: url) } catch {
            return .failure(.failed(error.localizedDescription))
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 403 {
            let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure(.forbidden(msg))
        }
        if code == 404 {
            guard let (d, r) = try? await session.data(from: baseURL.appendingPathComponent("api/terminals")),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let ids = try? JSONDecoder().decode([String].self, from: d) else {
                return .failure(.failed("The environment did not list its terminals."))
            }
            return .success(ids.map { TerminalSessionStatus(terminalId: $0, status: "running") })
        }
        guard code == 200, let p = try? JSONDecoder().decode(Payload.self, from: data) else {
            let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure(.failed(body.isEmpty ? "The request failed (\(code))." : body))
        }
        return .success(p.terminals)
    }
}
