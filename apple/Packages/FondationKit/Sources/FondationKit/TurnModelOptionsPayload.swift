import Foundation

/// `modelSelection.options` sent with a turn: the composer's Effort level and, for the
/// providers that show it (Claude, Cursor), the Thinking switch. The daemon passes them to the
/// provider adapter (`claude --effort`, Codex `turn/start.effort`); the replay agent records them.
public enum TurnModelOptionsPayload {
    public static let effortLevels = ["low", "medium", "high", "xhigh", "max"]

    /// Shows "Thinking" only for Claude and Cursor models.
    public static func supportsThinking(providerName: String?) -> Bool {
        let p = (providerName ?? "").lowercased()
        return p.hasPrefix("claude") || p.hasPrefix("cursor")
    }

    /// Claude catalog: `fastMode` exists on the Opus models and on Fable 5.2, not on Sonnet or
    /// Haiku, nor on Opus 5.6 (its Fast mode is only on Google Cloud, not through the Claude CLI).
    /// Used when the daemon gave no descriptor (built-in Claude list).
    public static func claudeModelSupportsFastMode(_ modelId: String) -> Bool {
        let m = modelId.lowercased()
        if m.contains("opus-5-6") || m.contains("opus-5.6") { return false }
        return m.contains("opus") || m.contains("fable-5-2")
    }

    /// JSON object for `send_turn.model_options`, nil when there is nothing to send.
    /// `fastMode` and `agent` are only passed for a model that has them (the app hides the controls
    /// otherwise, so nothing is sent).
    public static func json(effort: String?, thinking: Bool?, fastMode: Bool? = nil, agent: String? = nil,
                            selects: [String: String]? = nil) -> [String: Any]? {
        var o: [String: Any] = [:]
        if let selects, !selects.isEmpty { o["selects"] = selects } // [wave19] Descripteurs select génériques
        if let effort, effortLevels.contains(effort) { o["reasoning_effort"] = effort }
        if let thinking { o["thinking"] = thinking }
        if let fastMode { o["fast_mode"] = fastMode }
        if let agent, !agent.isEmpty { o["agent"] = agent }
        return o.isEmpty ? nil : o
    }
}
