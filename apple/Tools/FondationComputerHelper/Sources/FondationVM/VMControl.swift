import ComputerHelperCore
import Foundation

/// The `vm_*` control requests of the host helper (P4), for the daemon's `VmService`. They come
/// with the token like the other control requests (`RequestRouter.vmControl`); errors carry
/// `VMError.code` and its fixed text.
///
/// | request      | args                                         | result            |
/// |--------------|----------------------------------------------|-------------------|
/// | `vm_host`    | none                                         | `VMHostInfo`      |
/// | `vm_list`    | none                                         | `[VMStatus]`      |
/// | `vm_status`  | `vmId`                                       | `VMStatus`        |
/// | `vm_create`  | `name`, `cpuCount`, `memoryBytes`, `diskBytes` | `VMStatus`      |
/// | `vm_update`  | `vmId`, `name?`, `cpuCount?`, `memoryBytes?` | `VMStatus`        |
/// | `vm_install` | `vmId`, `image` (`ImageSource`)              | `VMStatus`        |
/// | `vm_start`   | `vmId`                                       | `VMStatus`        |
/// | `vm_stop`    | `vmId`                                       | `VMStatus`        |
/// | `vm_delete`  | `vmId`                                       | `{}`              |
/// | `vm_show`    | `vmId`                                       | `{}`              |
///
/// `vm_start` makes `router` accept the guest's vsock connections of that run; `vm_stop` and
/// `vm_delete` drop the VM's link.
public struct VMControl: Sendable {
    /// Shows the window of a running VM (`VZBackend.show` on the main actor).
    public typealias Shower = @Sendable (_ handle: any VMHandle, _ title: String) async throws -> Void

    private let manager: VMManager
    private let router: VMRouter
    private let show: Shower

    public init(manager: VMManager, router: VMRouter, show: @escaping Shower) {
        self.manager = manager
        self.router = router
        self.show = show
    }

    public func handle(id: String, tool: String, args: JSONValue) async -> HelperResponse {
        do {
            return .success(id: id, result: try await run(tool: tool, args: args))
        } catch let error as VMError {
            return .failure(id: id, rawCode: error.code, error.message)
        } catch {
            let e = VMError.failed(errorText(error))
            return .failure(id: id, rawCode: e.code, e.message)
        }
    }

    private func run(tool: String, args: JSONValue) async throws -> JSONValue {
        switch tool {
        case "vm_host":
            return try json(VMHostInfo(await manager.host()))
        case "vm_list":
            return try json(await manager.list())
        case "vm_status":
            return try json(try await manager.status(vmId(args)))
        case "vm_create":
            let spec = try decode(VMSpec.self, args)
            return try json(try await manager.create(spec))
        case "vm_update":
            let patch = try decode(Patch.self, args)
            return try json(
                try await manager.update(
                    try vmId(args), name: patch.name, cpuCount: patch.cpuCount, memoryBytes: patch.memoryBytes))
        case "vm_install":
            let id = try vmId(args)
            guard let raw = args["image"] else { throw VMError.invalidArgs("image is missing") }
            let image = try decode(ImageSource.self, raw)
            try await manager.install(id, image: image)
            return try json(try await manager.status(id))
        case "vm_start":
            let id = try vmId(args)
            let status = try await manager.start(id)
            if let handle = await manager.handle(id) { await router.listen(vmId: id, handle: handle) }
            return try json(status)
        case "vm_stop":
            let id = try vmId(args)
            let status = try await manager.stop(id)
            await router.forget(id)
            return try json(status)
        case "vm_delete":
            let id = try vmId(args)
            try await manager.delete(id)
            await router.forget(id)
            return .emptyObject
        case "vm_show":
            let id = try vmId(args)
            let status = try await manager.status(id)
            guard status.state == .running, let handle = await manager.handle(id) else { throw VMError.notRunning }
            try await show(handle, status.name)
            return .emptyObject
        default:
            throw VMError.invalidArgs("unknown tool")
        }
    }

    private struct Patch: Decodable {
        var name: String?
        var cpuCount: Int?
        var memoryBytes: UInt64?
    }

    private func vmId(_ args: JSONValue) throws -> String {
        guard let id = args["vmId"]?.stringValue, !id.isEmpty else { throw VMError.invalidArgs("vmId is missing") }
        return id
    }

    private func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
        } catch {
            throw VMError.invalidArgs("bad arguments")
        }
    }

    private func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }
}
