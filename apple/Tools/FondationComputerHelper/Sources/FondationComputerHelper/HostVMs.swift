import ComputerHelperCore
import Foundation
import FondationVM

/// The bots' VMs on the host helper (socket mode only, P4): `VMManager` on Virtualization.framework,
/// `VMRouter` for the `vm` workspace requests and `VMControl` for the `vm_*` control requests.
///
/// `forward` is `VMRouter.forward` and nothing else: the guest error filter (`GuestReply.clean`)
/// lives there. Each start refreshes the guest install kit (`GuestInstallKit.prepareShare`) from
/// this helper's own bundle; a bare `swift build` binary has none, so it shares an empty folder.
struct HostVMs {
    let forward: RequestRouter.VMForward
    let control: RequestRouter.VMControlHandler
    let neverCaptureChanged: @Sendable () async -> Void

    static func make(state: HelperState) -> HostVMs {
        let helperApp = Bundle.main.bundleURL
        var prepare = VMManager.defaultSharePreparer
        if helperApp.pathExtension == "app" {
            prepare = { id, dir in try GuestInstallKit.prepareShare(vmId: id, dir: dir, helperApp: helperApp) }
        }
        let manager = VMManager(backend: VZBackend(), prepareShare: prepare)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let router = VMRouter(
            manager: manager, hostHelperVersion: version, neverCapture: { await state.neverCapture })
        let control = VMControl(
            manager: manager, router: router,
            show: { handle, title in try await MainActor.run { try VZBackend.show(handle, title: title) } })
        return HostVMs(
            forward: { line, vmId in await router.forward(requestLine: line, vmId: vmId) },
            control: { id, tool, args in await control.handle(id: id, tool: tool, args: args) },
            neverCaptureChanged: { await router.pushNeverCapture() })
    }
}
