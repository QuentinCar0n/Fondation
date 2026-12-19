import Darwin
import Foundation
import Testing

@testable import ComputerHelperCore

@Suite(.serialized)
struct SocketTests {
    @Test func socketIsOwnerOnly() async throws {
        let dir = shortSocketDir()
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("computer.sock")
        let server = try UnixLineServer(path: path) { $0 }
        #expect(mode(dir) == 0o700)
        #expect(mode(path) == 0o600)
        var st = stat()
        #expect(lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK)

        let fresh = (shortSocketDir() as NSString).appendingPathComponent("computer.sock")
        defer { try? FileManager.default.removeItem(atPath: (fresh as NSString).deletingLastPathComponent) }
        let other = try UnixLineServer(path: fresh) { $0 }
        #expect(mode((fresh as NSString).deletingLastPathComponent) == 0o700)
        _ = (server, other)
    }

    @Test func staleSocketIsReplaced() async throws {
        let dir = shortSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = (dir as NSString).appendingPathComponent("computer.sock")
        // A dead helper's socket: bound, never unlinked, nobody listening.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = try UnixSocket.address(path)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(rc == 0)
        close(fd)
        #expect(FileManager.default.fileExists(atPath: path))

        let server = try UnixLineServer(path: path) { "echo:" + $0 }
        let task = Task { await server.run() }
        #expect(try await exchange(path: path, line: "hi") == "echo:hi")
        // A live helper is not taken over.
        #expect(throws: UnixLineServerError.alreadyRunning) { try UnixLineServer(path: path) { $0 } }
        server.stop()
        await task.value
        #expect(!FileManager.default.fileExists(atPath: path))

        // Something that is not a socket is left alone.
        FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
        #expect(throws: UnixLineServerError.notASocket) { try UnixLineServer(path: path) { $0 } }
    }

    @Test func socketServesRouterRequests() async throws {
        let dir = shortSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("computer.sock")
        let (router, backend, _) = makeRouter()
        let server = try UnixLineServer(path: path) { await router.handle(line: $0) }
        let task = Task { await server.run() }
        async let a = exchange(path: path, line: requestLine("click", #"{"x":1,"y":1}"#, id: "a"))
        async let b = exchange(path: path, line: requestLine("status", id: "b"))
        let (ra, rb) = try await (decodeResponse(a), decodeResponse(b))
        #expect(ra.id == "a" && ra.ok)
        #expect(rb.id == "b" && rb.result?["running"] == .bool(true))
        let bad = try decodeResponse(try await exchange(path: path, line: requestLine("click", token: "x", id: "c")))
        #expect(bad.error?.message == "bad token")
        #expect(backend.callNames.contains("click"))
        server.stop()
        await task.value
    }

    /// I1: the daemon hangs up during a long `type`: the request task is cancelled and typing
    /// stops at the hold point.
    @Test(.timeLimit(.minutes(1))) func peerCloseCancelsLongAction() async throws {
        let dir = shortSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("computer.sock")
        let backend = FakeBackend(holdAfter: 2)
        let (router, _, _) = makeRouter(backend)
        let server = try UnixLineServer(path: path) { await router.handle(line: $0) }
        let task = Task { await server.run() }
        let client = try RawClient(path: path)
        client.send(requestLine("type", #"{"text":"hello"}"#) + "\n")
        for await _ in backend.reached { break }
        client.close()
        var outcome: HelperFailure??
        for await f in backend.finished {
            outcome = f
            break
        }
        #expect(outcome == .some(ToolContext.cancelled))
        #expect(backend.typed.withLock { $0 } == "he")
        server.stop()
        await task.value
    }

    @Test func twoLinesOnOneConnectionAreAnsweredInOrder() async throws {
        let dir = shortSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("computer.sock")
        let (router, _, _) = makeRouter()
        let server = try UnixLineServer(path: path) { await router.handle(line: $0) }
        let task = Task { await server.run() }
        let client = try RawClient(path: path)
        client.send(requestLine("app_list", id: "one") + "\n" + requestLine("status", id: "two") + "\n")
        let first = try await offPool { client.readLine() }
        let second = try await offPool { client.readLine() }
        client.close()
        #expect(try decodeResponse(try #require(first)).id == "one")
        #expect(try decodeResponse(try #require(second)).id == "two")
        server.stop()
        await task.value
    }

    @Test func oversizeLineIsAnsweredThenClosed() async throws {
        let dir = shortSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("computer.sock")
        let server = try UnixLineServer(path: path, maxLineBytes: 1024) { $0 }
        let task = Task { await server.run() }
        let client = try RawClient(path: path)
        client.send(String(repeating: "x", count: 4096))
        let reply = try await offPool { client.readLine() }
        let next = try await offPool { client.readLine() }
        client.close()
        let r = try decodeResponse(try #require(reply))
        #expect(r.error == HelperErrorBody(code: .invalidArgs, message: "line too long"))
        #expect(next == nil)
        server.stop()
        await task.value
    }

    @Test func stopIsIdempotentAndCancellationStops() async throws {
        let dir = shortSocketDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("computer.sock")
        let server = try UnixLineServer(path: path) { $0 }
        let task = Task { await server.run() }
        #expect(try await exchange(path: path, line: "a") == "a")
        server.stop()
        server.stop()
        await task.value
        server.stop()
        await server.run()
        #expect(!FileManager.default.fileExists(atPath: path))

        // Stopped before it ever ran.
        let idle = try UnixLineServer(path: path) { $0 }
        idle.stop()
        idle.stop()
        await idle.run()
        #expect(!FileManager.default.fileExists(atPath: path))

        // Cancelling the task that runs the server stops it.
        let cancellable = try UnixLineServer(path: path) { $0 }
        let t = Task { await cancellable.run() }
        #expect(try await exchange(path: path, line: "b") == "b")
        t.cancel()
        await t.value
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
