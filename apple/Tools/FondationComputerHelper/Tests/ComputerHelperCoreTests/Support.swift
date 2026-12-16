import Foundation
import Synchronization

@testable import ComputerHelperCore

let testToken = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

/// A request line as `SocketHelperClient` writes it (serde field order of `HelperRequest`).
func requestLine(_ tool: String, _ args: String = "{}", token: String? = testToken, id: String = "r1")
    -> String
{
    let tokenPart = token.map { #""token":"\#($0)","# } ?? ""
    return #"{"id":"\#(id)",\#(tokenPart)"tool":"\#(tool)","args":\#(args),"workspace":{"kind":"session"}}"#
}

func decodeResponse(_ line: String) throws -> HelperResponse {
    try JSONDecoder().decode(HelperResponse.self, from: Data(line.utf8))
}

func jsonValue(_ line: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
}

func encodeLine<T: Encodable>(_ value: T) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
}

/// Records calls; `type` types one character per step and can hold after `holdAfter` of them.
final class FakeBackend: ToolBackend {
    let calls = Mutex<[String]>([])
    let typed = Mutex<String>("")
    /// `ToolContext.turnGeneration` of each call that reached the backend.
    let generations = Mutex<[UInt64]>([])
    let holdAfter: Int?
    let reached: AsyncStream<Void>
    let proceed: AsyncStream<Void>
    /// One element per finished `type`: the failure it ended with, or nil on success.
    let finished: AsyncStream<HelperFailure?>
    private let reachedCont: AsyncStream<Void>.Continuation
    private let proceedCont: AsyncStream<Void>.Continuation
    private let finishedCont: AsyncStream<HelperFailure?>.Continuation
    let statusValue: HelperStatusDTO

    init(holdAfter: Int? = nil, status: HelperStatusDTO = HelperStatusDTO(accessibility: true, screenRecording: true, version: "test-1")) {
        self.holdAfter = holdAfter
        (reached, reachedCont) = AsyncStream.makeStream(of: Void.self)
        (proceed, proceedCont) = AsyncStream.makeStream(of: Void.self)
        (finished, finishedCont) = AsyncStream.makeStream(of: HelperFailure?.self)
        statusValue = status
    }

    func release() { proceedCont.yield() }

    var callNames: [String] { calls.withLock { $0 } }

    func run(tool: String, args: JSONValue) async throws -> ToolOutput {
        calls.withLock { $0.append(tool) }
        return ToolOutput(result: .object(["tool": .string(tool)]), screenshotJpegB64: "AAAA")
    }

    func run(tool: String, args: JSONValue, context: ToolContext) async throws -> ToolOutput {
        generations.withLock { $0.append(context.turnGeneration) }
        guard tool == "type" else { return try await run(tool: tool, args: args) }
        calls.withLock { $0.append(tool) }
        let text = args["text"]?.stringValue ?? ""
        do {
            for (i, ch) in text.enumerated() {
                try await context.checkInterrupted()
                typed.withLock { $0.append(ch) }
                if i + 1 == holdAfter {
                    reachedCont.yield()
                    // Ends early if the request task is cancelled.
                    for await _ in proceed { break }
                }
            }
        } catch {
            finishedCont.yield(error as? HelperFailure)
            throw error
        }
        finishedCont.yield(nil)
        return ToolOutput(result: .object(["typed": .int(Int64(text.count))]))
    }

    func status() async -> HelperStatusDTO {
        calls.withLock { $0.append("status") }
        return statusValue
    }

    func inspect(tool: String, args: JSONValue) async -> InspectDTO {
        calls.withLock { $0.append("inspect") }
        return InspectDTO(frontmostApp: "com.apple.TextEdit", elementApp: args["app"]?.stringValue, elementRole: "AXButton")
    }
}

func makeRouter(_ backend: FakeBackend = FakeBackend(), state: HelperState = HelperState())
    -> (RequestRouter, FakeBackend, HelperState)
{
    (RequestRouter(backend: backend, state: state, token: { testToken }), backend, state)
}

/// Short socket path in the temporary folder (sun_path is 104 bytes).
func shortSocketDir() -> String {
    let base = NSTemporaryDirectory()
    let name = "fch-" + UUID().uuidString.prefix(8)
    return (base as NSString).appendingPathComponent(String(name))
}

func exchange(path: String, line: String) async throws -> String {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global().async {
            cont.resume(with: Result { try UnixSocket.exchange(path: path, line: line) })
        }
    }
}

func mode(_ path: String) -> Int {
    var st = stat()
    guard lstat(path, &st) == 0 else { return -1 }
    return Int(st.st_mode & 0o777)
}

/// Runs blocking socket code off the cooperative pool.
func offPool<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global().async { cont.resume(with: Result { try body() }) }
    }
}

/// A raw client that keeps its connection open across lines.
final class RawClient: Sendable {
    let fd: Int32

    init(path: String) throws {
        fd = try UnixSocket.connect(path)
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    func send(_ text: String) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return }
            offset += n
        }
    }

    /// Next line, or nil on EOF or timeout.
    func readLine() -> String? {
        var out: [UInt8] = []
        var byte: UInt8 = 0
        while true {
            let n = read(fd, &byte, 1)
            if n != 1 { return out.isEmpty ? nil : String(decoding: out, as: UTF8.self) }
            if byte == UInt8(ascii: "\n") { return String(decoding: out, as: UTF8.self) }
            out.append(byte)
        }
    }

    func close() { _ = Darwin.close(fd) }
}
