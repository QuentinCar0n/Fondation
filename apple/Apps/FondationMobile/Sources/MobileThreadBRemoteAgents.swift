import FondationKit
import Foundation

// [threads-B] T3 thread-subagent-group.tsx subagentThreadTarget: a task delegated to a linked machine
// opens there as a read-only view ("Opens a read-only view of this agent's thread on <machine>").
// Daemon: GET /api/threads/{id}/remote-agents (thread_remote_agents.rs), polled while the cards show.

struct MobileThreadBRemoteAgent: Decodable, Equatable {
    let itemId: String
    let environmentId: String
    let label: String
    let childThreadId: String
    let status: String
}

@MainActor @Observable
final class MobileThreadBRemoteAgents {
    static let shared = MobileThreadBRemoteAgents()
    private(set) var byThread: [String: [MobileThreadBRemoteAgent]] = [:]

    func remote(threadId: String, childThreadId: String?) -> MobileThreadBRemoteAgent? {
        guard let childThreadId else { return nil }
        return byThread[threadId]?.first { $0.childThreadId == childThreadId }
    }

    func refresh(store: FondationStoreViewModel, threadId: String) async {
        struct Body: Decodable { let agents: [MobileThreadBRemoteAgent] }
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/remote-agents")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        guard let body = try? d.decode(Body.self, from: data) else { return }
        if byThread[threadId] != body.agents { byThread[threadId] = body.agents }
    }
}
