import AppKit
import ComputerHelperCore
import FondationComputerLocalData
import FondationComputerMessages
import FondationVM
import os

/// Starts the takeover and lock monitors, the banner and the transport of `mode`.
///
/// Permissions (Accessibility, Screen Recording, Input Monitoring) are never requested on their
/// own: `status` reports what is missing and the tools answer `permission_missing`. The only
/// prompts are the ones macOS shows when a granted API is first used, and the ones the Mac
/// app's guided setup asks for, one at a time (`PermissionRequests`, socket mode).
@MainActor
final class HelperAppDelegate: NSObject, NSApplicationDelegate {
    private let mode: HelperLaunch.Mode
    private let state: HelperState
    private let backend = SystemBackend()
    private var banner: BannerPanel?
    private var server: UnixLineServer?
    private var serving: Task<Void, Never>?
    private var instanceLock: InstanceLock?
    // Remote desktop (spec 2026-12-16): socket mode only.
    private var desktopServer: DesktopServer?
    private var desktopController: DesktopController?
    private var desktopIndicator: DesktopIndicator?
    private let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "app")

    init(mode: HelperLaunch.Mode) {
        self.mode = mode
        // The socket helper keeps the last `never_capture` list across restarts. A stdio child
        // (dev and tests) keeps it in memory, so it never rewrites the login item's file.
        let path =
            mode == .socket
            ? HelperLaunch.neverCapturePath(applicationSupport: HelperLaunch.applicationSupport)
            : nil
        self.state = HelperState(neverCapturePath: path)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let support = HelperLaunch.applicationSupport
        if mode != .stdio {
            // One socket (or guest) helper per data folder, taken before anything starts (a login item
            // start and a relaunch can race past the stale-socket check).
            guard let lock = InstanceLock.acquire(path: HelperLaunch.lockPath(applicationSupport: support))
            else {
                log.info("helper_already_running")
                // A prompt asked through the launch arguments goes to the helper that runs.
                PermissionRequests.forward(arguments: CommandLine.arguments)
                NSApp.terminate(nil)
                return
            }
            instanceLock = lock
        }
        let auth = HelperLaunch.auth(
            for: mode, tokenPath: HelperLaunch.tokenPath(applicationSupport: support))
        // `imessage_poll` and `imessage_send` (P3): not tools, outside the policy; accepted
        // only from the daemon process (socket peer check: signed fondationd holding the app
        // daemon's daemon.lock and running as its launchd job or as the app's own child that
        // the app registered with `app_register_child`; never on stdio); they never log a
        // text or a handle. The registrations live in this process's memory only.
        // Guest mode (P4): no peer is the daemon and nothing registers, so `imessage_*` and
        // `app_register_child` are refused in the VM (the host never relays them either).
        let registry = AppChildRegistry.system()
        let peerCheck =
            mode == .socket
            ? PeerCodeInspector.daemonCheck(
                helperBundlePath: Bundle.main.bundleURL.path,
                daemonLockPath: HelperLaunch.daemonLockPath(applicationSupport: support),
                daemonDataDir: HelperLaunch.computerDir(applicationSupport: support).path,
                registry: registry)
            : DaemonPeerCheck.refuseAll
        let registrar =
            mode == .socket ? AppChildRegistrar.system(registry: registry) : AppChildRegistrar.refuseAll
        // `vm` workspace and `vm_*` control requests (P4): socket mode only (`HostVMs`).
        let vms = mode == .socket ? HostVMs.make(state: state) : nil
        let router = RequestRouter(
            backend: backend, state: state, auth: auth,
            extra: mode == .guest ? nil : LocalDataRequests.chain(MessagesRequests().routerHandler, LocalDataRequests().routerHandler),
            peerCheck: peerCheck, registrar: registrar, vmForward: vms?.forward, vmControl: vms?.control,
            neverCaptureChanged: vms?.neverCaptureChanged)

        let tapRunning = backend.startMonitoring(state: state)
        if !tapRunning { log.info("helper_takeover_tap_off") }
        reportMissingPermissions()
        // Guest mode: the relayed `set_banner` only arms the takeover detection; no floating
        // banner in the VM (controller ruling T9).
        if mode != .guest { banner = BannerPanel(state: state) }

        switch mode {
        case .socket:
            LoginItem.registerIfNeeded(log: log)
            startSocket(path: HelperLaunch.socketPath(applicationSupport: support), router: router)
            startDesktop(support: support, peerCheck: peerCheck)
            PermissionRequests.start(arguments: CommandLine.arguments, log: log)
        case .stdio:
            startStdio(router: router)
        case .guest:
            LoginItem.registerIfNeeded(log: log)
            startGuest(router: router)
        }
    }

    /// Opening the guest helper again (the install script on a second run) shows the setup.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if mode == .guest { GuestSetup.shared.show(log: log) }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        serving?.cancel()
        desktopServer?.stop()
        desktopController?.shutdown()
        desktopIndicator?.close()
        backend.stopMonitoring()
        banner?.close()
    }

    private func startSocket(path: String, router: RequestRouter) {
        do {
            let server = try UnixLineServer(
                path: path,
                peerHandler: { line, peer in await router.handle(line: line, peer: peer) })
            self.server = server
            serving = Task.detached { await server.run() }
            log.info("helper_socket_serving")
        } catch UnixLineServerError.alreadyRunning {
            // Another helper answers on the socket: leave it in charge.
            log.info("helper_already_running")
            NSApp.terminate(nil)
        } catch {
            log.error("helper_socket_failed error=\(String(describing: error), privacy: .public)")
            NSApp.terminate(nil)
        }
    }

    /// Remote desktop socket `desktop.sock` (spec 2026-12-16 section 5.1): the daemon's hello
    /// token must match `computer.token` (read again at each hello), and the peer must pass the
    /// same daemon check as `imessage_*` (signed fondationd holding the app daemon's lock, run
    /// as its launchd job or as the app's registered child). A failure leaves the tool socket
    /// running.
    private func startDesktop(support: URL, peerCheck: DaemonPeerCheck) {
        let tokenPath = HelperLaunch.tokenPath(applicationSupport: support)
        let controller = DesktopController()
        let indicator = DesktopIndicator { [weak controller] in controller?.stopAll() }
        controller.attach(ui: indicator)
        do {
            let server = try DesktopServer(
                path: HelperLaunch.desktopSocketPath(applicationSupport: support),
                expectedToken: { TokenAuth.readTokenFile(at: tokenPath) },
                peerAllowed: { peer in
                    peerCheck.isDaemon(peer) && peerCheck.holdsDaemonLock(peer)
                        && peerCheck.isAppDaemon(peer)
                },
                handlers: controller.handlers)
            server.start()
            desktopServer = server
            desktopController = controller
            desktopIndicator = indicator
            log.info("helper_desktop_socket_serving")
        } catch {
            log.error("helper_desktop_socket_failed error=\(String(describing: error), privacy: .public)")
        }
    }

    private func startStdio(router: RequestRouter) {
        serving = Task.detached {
            await HelperLaunch.serve(lines: FileHandle.standardInput.bytes.lines, router: router) {
                reply in
                FileHandle.standardOutput.write(Data((reply + "\n").utf8))
            }
            // stdin closed: the daemon is gone.
            await MainActor.run { NSApp.terminate(nil) }
        }
    }

    /// Guest mode: the lock, takeover and never captured checks run here, in the VM, through
    /// the same router; requests come from the host helper only.
    private func startGuest(router: RequestRouter) {
        let version =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let client = GuestClient(
            handler: { line in
                Data(await router.handle(line: String(decoding: line, as: UTF8.self)).utf8)
            },
            hello: {
                GuestHello(
                    protocolVersion: GuestProtocol.version, helperVersion: version,
                    accessibility: Permissions.accessibility, screenRecording: Permissions.screenRecording,
                    inputMonitoring: Permissions.inputMonitoring)
            },
            onLink: { up in Task { @MainActor in GuestSetup.shared.setConnected(up) } })
        serving = Task.detached { await client.run() }
        log.info("helper_guest_mode")
        if CommandLine.arguments.contains(GuestSetup.argument) { GuestSetup.shared.show(log: log) }
    }

    private func reportMissingPermissions() {
        let backend = self.backend
        let log = self.log
        Task {
            let missing = HelperLaunch.missingPermissions(await backend.status())
            if !missing.isEmpty {
                log.info(
                    "helper_permissions_missing permissions=\(missing.joined(separator: ","), privacy: .public)"
                )
            }
        }
    }
}
