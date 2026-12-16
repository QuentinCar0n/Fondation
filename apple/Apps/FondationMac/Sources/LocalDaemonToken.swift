import FondationKit
import Foundation

extension DaemonSupervisor {
    /// The daemon this app launches and the data directory it passes to it (`--data-dir`), for
    /// its API token (final review I11). The daemon's `daemon.json` in that directory, with a
    /// live pid, says which port it serves, so the token only goes to that daemon. None for an
    /// explicit daemon (`FONDATION_DAEMON_URL`) or in Debug, where the app passes no data
    /// directory to the development daemon.
    nonisolated static func localDaemonRegistration() -> LocalDaemonRegistration? {
        #if DEBUG
        return nil
        #else
        guard explicitDaemonURL == nil else { return nil }
        let dataDir = appDataDirectory
        guard let sidecar = liveSidecar(in: dataDir) else { return nil }
        return LocalDaemonRegistration(baseURL: url(port: sidecar.port), dataDirectory: dataDir)
        #endif
    }

    /// At app start: the store and the direct calls find the local daemon's token through it.
    nonisolated static func registerLocalDaemonToken() {
        LocalDaemonAuth.shared.setProvider { DaemonSupervisor.localDaemonRegistration() }
    }
}
