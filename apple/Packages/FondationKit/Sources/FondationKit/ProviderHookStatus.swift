import SwiftUI

/// One provider status of a thread (`GET /api/threads/{id}/extension-statuses`).
public struct ProviderExtensionStatus: Decodable, Equatable, Sendable {
    public let key: String
    public let text: String
}

/// The Claude hook that runs now, as the daemon reports it.
public enum ProviderHookStatus {
    /// Status key of the running Claude hook (daemon `claude_hooks::HOOK_STATUS_KEY`).
    public static let key = "claude_hook"

    /// The hook status text ("Running Stop hook"), nil when no hook runs.
    public static func text(_ statuses: [ProviderExtensionStatus]) -> String? {
        statuses.first { $0.key == key && !$0.text.isEmpty }?.text
    }
}

extension FondationStoreViewModel {
    /// Provider statuses of `threadId`, nil when the daemon did not answer.
    public func fetchExtensionStatuses(threadId: String) async -> [ProviderExtensionStatus]? {
        let url = baseURL.appendingPathComponent("api/threads/\(threadId)/extension-statuses")
        guard let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode([ProviderExtensionStatus].self, from: data)
    }
}

/// The working row of a thread. The running hook is not spelled out under it: the "Working" row
/// already says the turn is busy (maintainer, 2026-12-16).
public struct ThreadWorkingIndicator: View {
    @UIModeSetting private var mode
    let store: FondationStoreViewModel
    let page: TimelinePage
    let palette: AgentThinkingIndicator.Palette
    let fontSize: CGFloat

    public init(store: FondationStoreViewModel, page: TimelinePage, palette: AgentThinkingIndicator.Palette, fontSize: CGFloat = 14) {
        self.store = store
        self.page = page
        self.palette = palette
        self.fontSize = fontSize
    }

    public var body: some View {
        if FActivity.usesActivityRow(mode) {
            // Simple mode, "Auto" indicator: "Running a command 29s" (FondationTimelineStyle.swift).
            FPageActivityRow(page: page, fontSize: fontSize - 1)
        } else {
            AgentThinkingIndicator(providerInstanceId: page.thread.providerInstanceId,
                                   startedAtMs: page.thread.runState.startedAtMs,
                                   seed: page.thread.id,
                                   palette: palette,
                                   fontSize: fontSize)
        }
    }
}
