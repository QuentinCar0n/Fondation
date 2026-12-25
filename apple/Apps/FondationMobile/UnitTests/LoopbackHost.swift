import Foundation
import Network

/// A host on this device for one test: every request gets the same answer, once it arrived whole.
final class LoopbackHost: Sendable {
    private let listener: NWListener

    init(status: Int = 200, answer: String) throws {
        listener = try NWListener(using: .tcp, on: .any)
        let reply = Data("HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(answer.utf8.count)\r\nConnection: close\r\n\r\n\(answer)".utf8)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.read(connection, Data(), reply)
        }
    }

    /// Its address, once it listens.
    func start() async throws -> URL {
        listener.start(queue: .global())
        for _ in 0..<500 {
            if case .ready = listener.state, let port = listener.port { return URL(string: "http://127.0.0.1:\(port.rawValue)")! }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.cannotConnectToHost)
    }

    func stop() { listener.cancel() }

    private static func read(_ connection: NWConnection, _ earlier: Data, _ reply: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, ended, error in
            let all = earlier + (data ?? Data())
            if isWhole(all) {
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            } else if ended || error != nil {
                connection.cancel()
            } else {
                read(connection, all, reply)
            }
        }
    }

    private static func isWhole(_ request: Data) -> Bool {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(decoding: request[..<end.lowerBound], as: UTF8.self).lowercased()
        let length = head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
        return request.count - end.upperBound >= length
    }
}
