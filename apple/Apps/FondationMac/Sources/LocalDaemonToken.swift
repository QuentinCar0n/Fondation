import FondationKit
import Foundation

extension DaemonSupervisor {
    /// The daemon this app talks to on this Mac and the file holding its API token (final
    /// review I11), so the token only goes to that daemon:
    /// - an explicit daemon (`FONDATION_DAEMON_URL`): `FONDATION_DAEMON_TOKEN_FILE`, else
    ///   `FONDATION_DAEMON_DATA_DIR`'s `api-token`, else none;
    /// - Debug: the development daemon (:7433), in whichever data directory has a live
    ///   `daemon.json` for that port (fondationd's default, or the app's);
    /// - Release: the app's daemon, from `daemon.json` in the data directory the launcher passes.
    nonisolated static func localDaemonRegistration() -> LocalDaemonRegistration? {
        if let explicit = explicitDaemonURL {
            return LocalDaemonRegistration.explicit(baseURL: explicit, environment: ProcessInfo.processInfo.environment)
        }
        #if DEBUG
        let port = 7433
        let candidates = [developmentDataDirectory, appDataDirectory]
        guard let dir = candidates.first(where: { liveSidecar(in: $0)?.port == port }) else { return nil }
        return LocalDaemonRegistration(baseURL: url(port: port), dataDirectory: dir)
        #else
        let dataDir = appDataDirectory
        guard let sidecar = liveSidecar(in: dataDir) else { return nil }
        return LocalDaemonRegistration(baseURL: url(port: sidecar.port), dataDirectory: dataDir)
        #endif
    }

    /// Data directory of a daemon started without `--data-dir`, as the development launch does
    /// (`fondationd up --port 7433`): fondationd's default, `~/.fondation/userdata`.
    nonisolated static var developmentDataDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".fondation/userdata", isDirectory: true)
    }

    /// At app start: the store and the direct calls find the local daemon's token through it.
    nonisolated static func registerLocalDaemonToken() {
        LocalDaemonAuth.shared.setProvider { DaemonSupervisor.localDaemonRegistration() }
    }
}
