import Foundation

// The output of the commands of a turn (issue #9): loaded when a row opens, followed by chunks, and
// loaded again when a chunk shows that some never came.

extension FondationStoreViewModel {
    /// Préfixe de `commandOutputErrors` quand le daemon n'a plus la sortie (suivi de `kept_since_ms`).
    public static let commandOutputGonePrefix = "fondation.output-gone:"

    /// The beginning of this output is no longer kept.
    public func commandOutputIsCut(_ commandId: String) -> Bool {
        // Read with the text, so that the note comes with the write that cut it.
        commandOutputs[commandId] != nil && commandOutputBuffer.cut.contains(commandId)
    }

    public func fetchCommandOutput(commandId: String) async {
        openedCommandOutputs.insert(commandId)
        commandOutputBuffer.beginFetch(commandId)
        do {
            let (data, resp) = try await session.data(from: baseURL.appendingPathComponent("api/command-output/\(commandId)"))
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                commandOutputBuffer.cancelFetch(commandId)
                commandOutputErrors[commandId] = (obj?["error"] as? String) ?? "HTTP \(http.statusCode)"
                return
            }
            // [ios-parity2] Sortie gardée en mémoire par le daemon : absente pour une commande d'avant son démarrage.
            if obj?["available"] as? Bool == false, let since = (obj?["kept_since_ms"] as? NSNumber)?.int64Value {
                commandOutputErrors[commandId] = Self.commandOutputGonePrefix + String(since)
                commandOutputBuffer.set("", bytes: 0, for: commandId)
                flushCommandOutputs()
                return
            }
            if let output = obj?["output"] as? String {
                commandOutputErrors[commandId] = nil
                commandOutputBuffer.set(output, bytes: (obj?["bytes"] as? NSNumber)?.intValue ?? output.utf8.count, for: commandId)
                flushCommandOutputs()
            } else {
                commandOutputBuffer.cancelFetch(commandId)
            }
        } catch {
            commandOutputBuffer.cancelFetch(commandId)
            commandOutputErrors[commandId] = error.localizedDescription
        }
    }

    /// A chunk of the stream. An opened output with a hole is loaded again.
    func commandOutputArrived(_ commandId: String, _ bytes: [UInt8], seq: Int?) {
        guard let seq else { return commandOutputBuffer.append(bytes, to: commandId) }
        if !commandOutputBuffer.append(bytes, to: commandId, seq: seq), openedCommandOutputs.contains(commandId) {
            Task { await fetchCommandOutput(commandId: commandId) }
        }
    }

    /// The stream started again: a command that ended meanwhile sends no other chunk.
    func reloadOpenedCommandOutputs() {
        for id in openedCommandOutputs { Task { await fetchCommandOutput(commandId: id) } }
    }
}
