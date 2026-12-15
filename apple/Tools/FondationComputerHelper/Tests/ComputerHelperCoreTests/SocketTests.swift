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
}
