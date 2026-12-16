// FondationComputerHelper.app: the daemon's hands on the Mac (SPEC 2.2). An accessory app (no
// Dock icon, `LSUIElement`) that serves the tool requests of `ComputerHelperCore` and shows the
// banner while a bot is in control.
//
// - Default: login item, Unix socket `~/Library/Application Support/Fondation/computer.sock`,
//   token read again from `computer.token` at each request.
// - `--stdio`: same router over stdin/stdout for `ProcessHelperClient` (empty token); quits
//   when stdin closes. No login item.
import AppKit
import ComputerHelperCore

let launchMode = HelperLaunch.mode(arguments: CommandLine.arguments)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = HelperAppDelegate(mode: launchMode)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
