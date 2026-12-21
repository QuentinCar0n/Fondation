import Foundation

/// `[mm:ss]` markers for the copy of a take sent to "Make issues" (#19). The draft never gets them
/// (owner decision): only this copy does, so the agent can quote moments of the recording.
public enum DictationTimestamps {
    /// Text pieces with their start in the recording (seconds), in order: a marker goes before the first
    /// piece of each `every`-second window that has words, starting with `[00:00]`.
    public static func annotate(_ pieces: [TimedWord], every: Double = 30) -> String {
        var out: [String] = []
        var lastWindow = -1
        for p in pieces {
            let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let window = max(0, Int(p.start / every))
            if window != lastWindow {
                lastWindow = window
                out.append(marker(Double(window) * every))
            }
            out.append(text)
        }
        return TranscriptText.join(out)
    }

    /// Live words regrouped by `every`-second window, each group cleaned by `finish` (punctuation,
    /// vocabulary) like the draft text.
    public static func windows(_ words: [TimedWord], every: Double = 30, finish: (String) -> String) -> [TimedWord] {
        var groups: [Int: [String]] = [:]
        for w in words { groups[max(0, Int(w.start / every)), default: []].append(w.text) }
        return groups.keys.sorted().map { k in
            TimedWord(text: finish(TranscriptText.join(groups[k] ?? [])), start: Double(k) * every, end: Double(k + 1) * every)
        }
    }

    public static func marker(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "[%02d:%02d]", s / 60, s % 60)
    }

    /// The message "Make issues" sends to the current thread: issue drafts first, nothing created before
    /// the user says so (owner decision).
    public static func makeIssuesPrompt(_ marked: String) -> String {
        """
        Turn this spoken test feedback into GitHub issues, one per problem. Show me the issue drafts first \
        (title, steps, expected, actual, the [mm:ss] moment) and wait for my go before creating any issue.

        \(marked)
        """
    }
}
