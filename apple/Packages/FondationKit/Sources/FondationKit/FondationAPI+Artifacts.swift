import Foundation

extension FondationStoreViewModel {
    /// State and versions of an artifact, oldest first. Nil without an answer.
    func artifactDetail(_ id: String) async -> ArtifactDetailDTO? {
        await artifactGet("api/artifacts/\(id)")
    }

    /// One version with its page. Nil without an answer, or when the version is no longer kept.
    func artifactVersion(_ id: String, _ version: Int) async -> ArtifactVersionDTO? {
        await artifactGet("api/artifacts/\(id)/versions/\(version)")
    }

    private func artifactGet<T: Decodable & Sendable>(_ path: String) async -> T? {
        guard let (data, response) = try? await session.data(from: baseURL.appendingPathComponent(path)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Asks the agent to change an artifact: a normal message of its chat, sent at once when the host
    /// answers. Without an answer it waits in the outbox (#16) and leaves by itself, with the same ids and the
    /// same route, so a try whose answer was lost runs once. `m` keeps its route for a retry after a failure.
    func askArtifactChange(_ m: inout OutboxMessage, outbox: MessageOutbox = .shared) async -> ArtifactAsk {
        m.environment = outboxEnvironment
        // Behind what already waits in this chat: messages leave in the order they were written.
        guard isConnected, !outbox.messages(for: m.threadId).contains(where: { $0.sendState != .failed }) else {
            outbox.add(m, connected: false)
            let chat = m.threadId
            if isConnected { Task { await outbox.run(chat, host: self) } }
            return .waits
        }
        if m.route == nil { m.route = outboxRoute(m) }
        var reply = await outboxSend(m)
        if reply.busy, m.route == .turn { // a turn the lists of this device do not show yet
            m.route = .followUp("auto")
            reply = await outboxSend(m)
        }
        if (200..<300).contains(reply.status) { return .sent }
        guard reply.status == 0 || reply.status == 503 else { return .failed(reply.failure ?? "Not sent") }
        outbox.add(m, connected: false)
        return .waits
    }
}

/// What became of a change asked for an artifact.
enum ArtifactAsk: Equatable {
    case sent
    /// In the outbox: it leaves with the connection.
    case waits
    case failed(String)
}

extension MessageOutbox {
    /// The change of this artifact that did not leave this device yet, the last one written.
    func artifactChange(_ artifactId: String, in threadId: String) -> OutboxMessage? {
        messages.last { $0.threadId == threadId && ArtifactReference.extract($0.text).reference?.id == artifactId }
    }
}
