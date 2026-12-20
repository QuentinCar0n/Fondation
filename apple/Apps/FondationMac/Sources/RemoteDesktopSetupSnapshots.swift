import AppKit
import FondationJumpspace
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG
/// FONDATION_RENDER_RD_SETUP=<folder>: renders the Remote desktop setup (section rows and sheet)
/// in each state to PNG, dark and light, then quits. Synthetic states only: no daemon, no helper,
/// never a real permission prompt or a change to the privacy settings.
enum RemoteDesktopSetupSnapshots {
    @MainActor static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_RD_SETUP"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let t0 = Date()
        func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

        var checking = HelperPermissionSetup()
        checking.update(running: false, screenRecording: nil, accessibility: nil, now: t0)

        var off = HelperPermissionSetup()
        off.update(running: false, screenRecording: nil, accessibility: nil, now: t0)

        var two = HelperPermissionSetup()
        two.update(running: true, screenRecording: false, accessibility: false, now: t0)

        var screenAsked = two
        screenAsked.asked(.screenRecording, at: t0)

        var relaunched = screenAsked
        relaunched.returned(at: at(1))
        relaunched.relaunched(.screenRecording, at: at(3))

        var one = HelperPermissionSetup()
        one.update(running: true, screenRecording: true, accessibility: false, now: t0)
        one.asked(.accessibility, at: t0)

        var stale = one
        stale.returned(at: at(1))

        var ready = HelperPermissionSetup()
        ready.update(running: true, screenRecording: true, accessibility: true, now: t0)

        let sheets: [(String, HelperPermissionSetup, Date, Bool, Bool)] = [
            ("checking", checking, t0, false, true),
            ("helper-off", off, at(HelperPermissionSetup.helperTimeout + 1), false, true),
            ("two-left", two, t0, false, true),
            ("screen-recording-asked", screenAsked, at(1), false, true),
            ("screen-recording-relaunched", relaunched, at(4), true, true),
            ("accessibility-left", one, at(2), false, true),
            ("stale", stale, at(1 + HelperPermissionSetup.staleDelay), false, true),
            ("ready", ready, t0, false, true),
        ]
        let rows: [(String, HelperPermissionSetup, Date)] = [
            ("checking", checking, t0),
            ("two-left", two, t0),
            ("stale", stale, at(1 + HelperPermissionSetup.staleDelay)),
            ("ready", ready, t0),
        ]
        for scheme in [ColorScheme.dark, .light] {
            let tag = scheme == .dark ? "dark" : "light"
            for (name, setup, now, relaunch, bundled) in sheets {
                let sheet = RemoteDesktopSetupSheetContent(
                    setup: setup, now: now, relaunched: relaunch, helperBundled: bundled,
                    onAsk: { _ in }, onOpenSettings: { _ in }, onReveal: {}, onRetry: {}, onClose: {})
                    .background(SettingsColors.window(scheme))
                write(sheet, scheme, out.appendingPathComponent("rd-setup-sheet-\(name)-\(tag).png"))
            }
            for (name, setup, now) in rows {
                let section = SSection("Remote desktop", subtitle: "Control this Mac from Fondation on your iPhone and iPad.") {
                    RemoteDesktopSetupRows(setup: setup, now: now, helperBundled: true, onSetUp: {}, onRetry: {})
                }
                .padding(24)
                .frame(width: 760)
                .background(SettingsColors.window(scheme))
                write(section, scheme, out.appendingPathComponent("rd-setup-rows-\(name)-\(tag).png"))
            }
        }
        print("remote desktop setup snapshots written to \(out.path)")
        exit(0)
    }

    @MainActor private static func write<V: View>(_ view: V, _ scheme: ColorScheme, _ url: URL) {
        let r = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        r.scale = 2
        guard let img = r.cgImage, let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
}
#endif
