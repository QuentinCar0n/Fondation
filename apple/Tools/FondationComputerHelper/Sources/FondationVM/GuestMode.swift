import CVsock
import ComputerHelperCore
import Foundation

/// Whether this helper runs as the guest helper of a bot's VM: in a virtual machine
/// (`kern.hv_vmm_present`) and with the marker the guest install kit writes
/// (`~/Library/Application Support/FondationGuest/guest.json`). Both are needed: a Mac user
/// who runs macOS in a VM of their own keeps the normal helper.
public enum GuestMode {
    public static func detect(vmmPresent: Bool, markerExists: Bool) -> Bool {
        vmmPresent && markerExists
    }

    public static var markerURL: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("FondationGuest/guest.json", isDirectory: false)
    }

    /// `sysctl kern.hv_vmm_present == 1`.
    public static func vmmPresent() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 else { return false }
        return value == 1
    }

    public static func isGuest() -> Bool {
        detect(vmmPresent: vmmPresent(), markerExists: FileManager.default.fileExists(atPath: markerURL.path))
    }
}

/// Guest end of the link: connects to the host, sends the hello, applies the welcome's
/// `never_capture` list through `handler` (the guest's own P1 router), then answers each
/// request line with `handler`, concurrently, replies matched by `id` on the host. Sends a new
/// hello whenever `hello()` changes (the user granted a permission). Reconnects every 2 s.
public final class GuestClient: Sendable {
    public static let retryDelay: Duration = .seconds(2)
    public static let helloPollInterval: Duration = .seconds(2)
    /// Id of the `never_capture` request made from the welcome.
    static let welcomeRequestId = "guest-welcome"

    private let port: UInt32
    private let handler: @Sendable (Data) async -> Data
    private let hello: @Sendable () -> GuestHello
    private let onLink: @Sendable (Bool) -> Void

    /// `onLink(true)` once the host's welcome arrived, `onLink(false)` when that connection
    /// ends (the guest setup checklist shows "Connected to Fondation" live).
    public init(
        port: UInt32 = GuestProtocol.port, handler: @escaping @Sendable (Data) async -> Data,
        hello: @escaping @Sendable () -> GuestHello, onLink: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.port = port
        self.handler = handler
        self.hello = hello
        self.onLink = onLink
    }

    /// Runs until the task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            let port = self.port
            let fd = await BlockingWork.run { cvsock_connect_host(port) }
            if fd >= 0 {
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                GuestProtocol.log.notice("guest_link_up")
                await session(read: handle, write: handle)
                // Through the handle, which is alive here: never a raw fd ARC may have closed.
                LineIO.shutdown(handle)
                GuestProtocol.log.notice("guest_link_down")
            }
            try? await Task.sleep(for: Self.retryDelay)
        }
    }

    /// One connection, until the host closes it or breaks the protocol.
    func session(read: FileHandle, write: FileHandle, pollInterval: Duration = GuestClient.helloPollInterval) async {
        let writer = LineWriter(write)
        let first = hello()
        guard await writer.send(LineIO.encode(HelloLine(hello: first))) else { return }
        var poll: Task<Void, Never>?
        defer { poll?.cancel() }
        let handler = self.handler
        var welcomed = false
        defer { if welcomed { onLink(false) } }
        do {
            for try await line in LineIO.lines(read) {
                if welcomed {
                    Task {
                        let reply = await handler(line)
                        _ = await writer.send(reply)
                    }
                    continue
                }
                guard let welcome = try? JSONDecoder().decode(WelcomeLine.self, from: line).welcome else {
                    GuestProtocol.log.notice("guest_bad_welcome")
                    return
                }
                welcomed = true
                _ = await handler(Self.neverCaptureLine(welcome.neverCapture))
                onLink(true)
                poll = pollHello(from: first, every: pollInterval, writer: writer)
            }
        } catch {
            GuestProtocol.log.notice("guest_read_failed")
        }
    }

    private func pollHello(from first: GuestHello, every interval: Duration, writer: LineWriter) -> Task<Void, Never> {
        let hello = self.hello
        return Task {
            var last = first
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                let now = hello()
                guard now != last else { continue }
                last = now
                guard await writer.send(LineIO.encode(HelloLine(hello: now))) else { return }
            }
        }
    }

    /// `never_capture` request for the guest's router (no token: the guest router takes none).
    static func neverCaptureLine(_ bundleIds: [String]) -> Data {
        LineIO.encode(
            HelperRequest(
                id: welcomeRequestId, token: nil, tool: HelperTools.neverCapture,
                args: .object(["bundleIds": .array(bundleIds.map(JSONValue.string))])))
    }
}
