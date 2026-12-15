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
    let holdAfter: Int?
    let reached: AsyncStream<Void>
    let proceed: AsyncStream<Void>
    private let reachedCont: AsyncStream<Void>.Continuation
    private let proceedCont: AsyncStream<Void>.Continuation
    let statusValue: HelperStatusDTO

    init(holdAfter: Int? = nil, status: HelperStatusDTO = HelperStatusDTO(accessibility: true, screenRecording: true, version: "test-1")) {
        self.holdAfter = holdAfter
        (reached, reachedCont) = AsyncStream.makeStream(of: Void.self)
        (proceed, proceedCont) = AsyncStream.makeStream(of: Void.self)
        statusValue = status
    }

    func release() { proceedCont.yield() }

    var callNames: [String] { calls.withLock { $0 } }

    func run(tool: String, args: JSONValue) async throws -> ToolOutput {
        calls.withLock { $0.append(tool) }
        return ToolOutput(result: .object(["tool": .string(tool)]), screenshotJpegB64: "AAAA")
    }

    func run(tool: String, args: JSONValue, context: ToolContext) async throws -> ToolOutput {
        guard tool == "type" else { return try await run(tool: tool, args: args) }
        calls.withLock { $0.append(tool) }
        let text = args["text"]?.stringValue ?? ""
        for (i, ch) in text.enumerated() {
            try await context.checkInterrupted()
            typed.withLock { $0.append(ch) }
            if i + 1 == holdAfter {
                reachedCont.yield()
                for await _ in proceed { break }
            }
        }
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
