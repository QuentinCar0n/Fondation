import CVsock
import Foundation
import Synchronization
import os

// Host-guest link of a bot's VM (P4). The guest helper connects to the host over vsock
// (`VMADDR_CID_HOST`, port 7100: only guest-initiated streams exist in a macOS guest), then:
//   guest -> host  {"hello":{...}}        (again later whenever its permissions change)
//   host -> guest  {"welcome":{...}}
//   host -> guest  P1 request lines, without "token", workspace {"kind":"session"}
//   guest -> host  P1 reply lines, matched by "id"
// One JSON object per line, like the Unix socket of P1.

public enum GuestProtocol {
    public static let port: UInt32 = 7100
    public static let version = 1
    /// Longest line read on the link. The guest is not trusted: a longer line closes the link.
    public static let maxLineBytes = 64 << 20
    /// Longest first line (the hello, the welcome): a longer one closes the link at once.
    public static let maxFirstLineBytes = 64 << 10
    /// How long the host waits for the hello and the welcome write of a new connection.
    public static let helloTimeout: Duration = .seconds(5)
    /// Later hellos (permission updates) reach `VMManager` at most once per interval; the
    /// newest one wins.
    public static let helloUpdateInterval: Duration = .seconds(1)
    /// Longest guest error message passed on to the daemon.
    public static let maxMessageChars = 300

    static let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "guest")
}

/// First line of the guest, and its later updates. `inputMonitoring` is optional: a guest
/// helper installed before it existed sends none (nil, the two-permission rule applies), so
/// the protocol version stays 1.
public struct GuestHello: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var helperVersion: String
    public var accessibility: Bool
    public var screenRecording: Bool
    public var inputMonitoring: Bool?

    public init(
        protocolVersion: Int, helperVersion: String, accessibility: Bool, screenRecording: Bool,
        inputMonitoring: Bool? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.helperVersion = helperVersion
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.inputMonitoring = inputMonitoring
    }
}

/// The host's answer to the first hello.
public struct GuestWelcome: Codable, Equatable, Sendable {
    public var vmId: String
    /// The daemon's `never_capture` list; the guest applies it through its own router.
    public var neverCapture: [String]

    public init(vmId: String, neverCapture: [String]) {
        self.vmId = vmId
        self.neverCapture = neverCapture
    }
}

struct HelloLine: Codable { var hello: GuestHello }
struct WelcomeLine: Codable { var welcome: GuestWelcome }

/// What the host reads of a guest line after the handshake: a reply (`id`) or a hello update.
struct GuestLineProbe: Decodable {
    var id: String?
    var hello: GuestHello?
}

enum LineIOError: Error { case tooLong }

/// Tells a reader loop to stop after its current read.
final class StopFlag: Sendable {
    private let flag = Atomic(false)
    var isStopped: Bool { flag.load(ordering: .relaxed) }
    func stop() { flag.store(true, ordering: .relaxed) }
}

enum LineIO {
    /// Lines of `handle`, split on `\n` only (never on other Unicode separators a JSON string
    /// may hold raw), without the newline; blank lines are skipped. Ends at end of file or on a
    /// read error. The blocking `read(2)` loop runs on its own dispatch queue, never on a Swift
    /// concurrency thread; `shutdown` wakes it on a socket.
    /// `firstMaxBytes` bounds the first line (the hello or the welcome).
    static func lines(
        _ handle: FileHandle, firstMaxBytes: Int = GuestProtocol.maxFirstLineBytes,
        maxBytes: Int = GuestProtocol.maxLineBytes
    ) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { cont in
            let box = StopFlag()
            DispatchQueue(label: "com.ultra.fondation.computer-helper.guest-reader").async {
                let fd = handle.fileDescriptor
                var line: [UInt8] = []
                var limit = firstMaxBytes
                var chunk = [UInt8](repeating: 0, count: 64 << 10)
                while !box.isStopped {
                    let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 {
                        cont.finish(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                        return
                    }
                    if n == 0 { break }
                    for byte in chunk[0..<n] {
                        if byte == 0x0A {
                            if !line.isEmpty {
                                cont.yield(Data(line))
                                limit = maxBytes
                            }
                            line.removeAll(keepingCapacity: true)
                        } else {
                            line.append(byte)
                            if line.count > limit {
                                cont.finish(throwing: LineIOError.tooLong)
                                return
                            }
                        }
                    }
                }
                cont.finish()
            }
            cont.onTermination = { _ in box.stop() }
        }
    }

    static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    /// Wakes a reader blocked on `handle` when it is a socket (no effect on a pipe).
    static func shutdown(_ handle: FileHandle) {
        _ = cvsock_shutdown(handle.fileDescriptor)
    }
}

/// Writes whole lines in order on a serial queue, never on a Swift concurrency thread: a guest
/// that stops reading fills the socket buffer and blocks the writer, not the caller.
final class LineWriter: Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "com.ultra.fondation.computer-helper.guest-writer")

    init(_ handle: FileHandle) {
        self.handle = handle
        _ = cvsock_no_sigpipe(handle.fileDescriptor)
    }

    /// `done(false)`: the write failed (the peer is gone).
    func send(_ line: Data, done: @escaping @Sendable (Bool) -> Void = { _ in }) {
        let handle = self.handle
        queue.async {
            var data = line
            data.append(0x0A)
            do {
                try handle.write(contentsOf: data)
                done(true)
            } catch {
                done(false)
            }
        }
    }

    func send(_ line: Data) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            send(line) { cont.resume(returning: $0) }
        }
    }
}
