import Foundation

/// Sample automations (the approved mockup's content) for SwiftUI previews and the debug
/// snapshot of the Automations screens (`FONDATION_AUTOMATIONS_SNAPSHOT`).
public enum AutomationsSample {
    public static let templates: [AutomationTemplateInfo] = [
        .init(id: "nightly_issue_fixer", name: "Nightly issue fixer",
              summary: "Tagged GitHub issues fixed one by one at night, draft PR + PDF report each.",
              meta: "GitHub · schedule · PDF", glyph: "🌙", tint: ["#1e3a8a", "#7c3aed"], available: true),
        .init(id: "ci_failure_triage", name: "CI failure triage",
              summary: "When CI goes red, find the cause, propose a fix, post a short report on the PR.",
              meta: "GitHub webhook · PR comment", glyph: "⚠︎", tint: ["#7c2d12", "#9a3412"], available: false),
        .init(id: "morning_pr_digest", name: "Morning PR digest",
              summary: "Every morning: open PRs, reviews waiting on you, stale branches.",
              meta: "Schedule · Today / iMessage", glyph: "☀︎", tint: ["#064e3b", "#065f46"], available: false),
        .init(id: "weekly_deps_update", name: "Weekly deps update",
              summary: "Bump dependencies, run tests, open one PR with a changelog.",
              meta: "Weekly · PR", glyph: "⟳", tint: ["#3f3f46", "#52525b"], available: false),
        .init(id: "release_notes", name: "Release notes",
              summary: "On a tag, write notes from merged PRs with screenshots.",
              meta: "Git tag · PDF / Markdown", glyph: "◎", tint: ["#831843", "#9d174d"], available: false),
        .init(id: "blank", name: "Blank automation",
              summary: "Trigger → steps → output, built with the same blocks.",
              meta: "Custom", glyph: "＋", tint: ["#27272a", "#3f3f46"], available: false),
    ]

    static func tonightAt1(_ now: Date = Date()) -> Int64 {
        var cal = Calendar.current
        cal.timeZone = .current
        let start = cal.startOfDay(for: now.addingTimeInterval(12 * 3600))
        return Int64((start.timeIntervalSince1970 + 3600) * 1000)
    }

    static func summary(_ text: String, passed: Int, total: Int) -> AutomationFixSummary {
        AutomationFixSummary(status: "fixed", cause: text,
                             tests: .init(command: "swift test", passed: passed, failed: 0, total: total, notes: nil),
                             risk: "low", blockedReason: nil, prTitle: nil)
    }

    @MainActor public static func store() -> AutomationsStore {
        let id = "aut_sample"
        let lastNight = tonightAt1() - 24 * 3600 * 1000
        let run = AutomationRun(id: "arun_1", automationId: id, startedAt: lastNight, endedAt: lastNight + 74 * 60 * 1000, status: "done",
                                stopReason: "queue_empty", manual: false, spentUsd: 3.40, digestSeen: true)
        let nightly = AutomationSummary(id: id, name: "Nightly issue fixer", scope: .projects(["fondation"]),
                                        queued: 3, needsReview: 3, nextRunAt: tonightAt1(), lastRun: run)
        let weekend = AutomationSummary(id: "aut_weekend", name: "Weekend fixer · augura", enabled: false,
                                        trigger: .init(timeOfDay: "02:00", endTime: "07:00", weekdays: [0, 6]),
                                        settings: .init(label: "night-shift"))
        let review: [AutomationRunItem] = [
            .init(id: "i212", runId: "arun_1", automationId: id, projectId: "fondation", projectName: "fondation", number: 212,
                  title: "Usage ring shows 0% after reconnect", url: "https://github.com/o/fondation/issues/212", status: "fixed",
                  durationMs: 18 * 60_000, costUsd: 1.42, costSource: "provider", branch: "auto/212-usage-ring",
                  prUrl: "https://github.com/o/fondation/pull/231", reportPath: "/r/fondation-212.pdf",
                  summary: summary("The ring read the cached limits before the tunnel reconnected.", passed: 312, total: 312)),
            .init(id: "i207", runId: "arun_1", automationId: id, projectId: "fondation", projectName: "fondation", number: 207,
                  title: "Crash when closing last side-panel tab", url: "https://github.com/o/fondation/issues/207", status: "fixed",
                  durationMs: 26 * 60_000, costUsd: 1.10, costSource: "provider", branch: "auto/207-crash-when-closing",
                  prUrl: "https://github.com/o/fondation/pull/232", reportPath: "/r/fondation-207.pdf",
                  summary: summary("Closing the last tab left the selection pointing at a removed index.", passed: 9, total: 9)),
            .init(id: "i199", runId: "arun_1", automationId: id, projectId: "fondation", projectName: "fondation", number: 199,
                  title: "Telegram channel drops long messages", url: "https://github.com/o/fondation/issues/199", status: "blocked",
                  tries: 2, durationMs: 31 * 60_000, costUsd: 0.88, reportPath: "/r/fondation-199.pdf",
                  summary: AutomationFixSummary(status: "blocked", cause: nil, tests: nil, risk: nil,
                                                blockedReason: "needs a Telegram test token", prTitle: nil)),
        ]
        let queue: [AutomationQueueItem] = [
            .init(automationId: id, projectId: "fondation", projectName: "fondation", number: 218,
                  title: "Settings switch invisible in Codex theme", url: "", position: 1),
            .init(automationId: id, projectId: "fondation", projectName: "fondation", number: 215,
                  title: "Worked-for shows ms on long replies", url: "", position: 2),
            .init(automationId: id, projectId: "fondation", projectName: "fondation", number: 214,
                  title: "iPad: bot Today empty after rotation", url: "", position: 3),
        ]
        let detail = AutomationDetail(
            automation: nightly, queue: queue, review: review, lastRun: run, lastRunItems: review,
            stats: AutomationStats(fixedThisWeek: 9, successRate: 0.75, avgMinutes: 22, costLastNight: 3.40),
            projects: [.init(id: "fondation", name: "fondation-ultra", repo: "o/fondation"),
                       .init(id: "augura", name: "augura-app", repo: "o/augura")],
            stopped: false)
        let weekendDetail = AutomationDetail(
            automation: weekend, queue: [], review: [], lastRun: nil, lastRunItems: [],
            stats: AutomationStats(fixedThisWeek: 0, successRate: nil, avgMinutes: nil, costLastNight: nil),
            projects: detail.projects, stopped: false)
        let digest = AutomationDigest(runId: "arun_1", automationId: id, automationName: "Nightly issue fixer",
                                      fixed: 2, failed: 0, blocked: 1, skipped: 0, spentUsd: 3.40, stopReason: "queue_empty")
        return AutomationsStore(sample: [nightly, weekend], details: [id: detail, "aut_weekend": weekendDetail],
                                templates: templates,
                                runs: [id: [AutomationRunRow(run: run, digest: digest)]],
                                reports: [id: review])
    }
}
