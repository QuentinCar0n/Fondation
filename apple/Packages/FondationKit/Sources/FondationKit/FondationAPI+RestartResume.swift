import Foundation

/// Turns a daemon restart interrupted (fondationd `restart_resume.rs`). The daemon resumes them
/// on its own when "Resume interrupted turns after restart" is on and the provider can resume its
/// session; otherwise the "Interrupted by restart" row offers Retry, which lands here.
public enum RestartResume {
    /// Error code of a run a restart ended (`boot_recovery::DAEMON_RESTARTED_CODE`).
    public static let code = "daemon_restarted"
    /// Daemon KV key of the setting (global; `settings.project.<id>.continueAfterRestart` overrides).
    public static let settingKey = "continueAfterRestart"
    /// The setting is on while the key is absent.
    public static let settingDefault = true
}

@MainActor
public extension FondationStoreViewModel {
    /// Retry of an "Interrupted by restart" row: the daemon resumes the agent's session with a
    /// short "continue" turn (never a copy of the user's message). `false` when the daemon refused
    /// (already resumed, or a newer turn ran since).
    @discardableResult
    func resumeAfterRestart(threadId: String) async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/threads/\(threadId)/resume-after-restart"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}
