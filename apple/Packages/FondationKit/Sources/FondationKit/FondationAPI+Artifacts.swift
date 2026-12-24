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

    /// Asks the agent to change an artifact: a normal message of its chat. The same ids on a retry,
    /// so a message whose answer was lost runs once. Nil when it went out, else why not.
    func askArtifactChange(_ message: String, threadId: String, runId: String, key: String) async -> String? {
        _ = await sendTurn(text: message, threadId: threadId, runId: runId, idempotencyKey: key)
        if (200..<300).contains(lastSendTurnStatus) { return nil }
        return sendTurnFailure ?? "Not sent"
    }
}
