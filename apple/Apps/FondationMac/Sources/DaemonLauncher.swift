import Foundation

/// Supervises the local `fondationd` Rust daemon and macOS Keep-Awake activity assertion.
@MainActor
final class DaemonSupervisor {
    private var process: Process?
    private var sleepAssertion: NSObjectProtocol?

    func ensureDaemonRunning(port: Int = 7433) async {
        // Check if fondationd is already listening locally
        if let url = URL(string: "http://127.0.0.1:\(port)/api/health") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 0.6
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                return
            }
        }

        guard let binary = locateDaemonBinary() else { return }
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["up", "--port", "\(port)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            self.process = proc
            try? await Task.sleep(for: .milliseconds(250))
        } catch {
            // User can still connect manually or run fondationd in terminal
        }
    }

    func updateKeepAwake(isWorking: Bool, enabled: Bool) {
        if isWorking && enabled {
            if sleepAssertion == nil {
                sleepAssertion = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                    reason: "Fondation Ultra agents are actively running"
                )
            }
        } else if let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
    }

    func shutdownIfOwned() {
        if let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
        process?.terminate()
        process = nil
    }

    private func locateDaemonBinary() -> URL? {
        let fm = FileManager.default
        let candidates: [URL] = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fondationd"),
            URL(fileURLWithPath: "/usr/local/bin/fondationd"),
            URL(fileURLWithPath: "/opt/homebrew/bin/fondationd"),
            // Dev workspace fallback
            URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Desktop/Documents/Notes/Project_Ultra/Ultra_OS/Dev App/fondation-ultra/target/release/fondationd")
        ]
        return candidates.first(where: { fm.isExecutableFile(atPath: $0.path) })
    }
}
