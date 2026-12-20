import FondationKit
import SwiftUI
import UIKit

#if DEBUG
/// Design check, not a user feature: with the launch argument `-FONDATION_RENDER_HOST_RELAUNCH 1`
/// the app draws every state of the Mac section ("Relaunch Mac app", "Restart Fondation
/// service") into PNG files under Documents/relaunch-mac, then quits. No daemon is contacted.
@MainActor
enum MobileHostRelaunchRenders {
    static func runIfRequested() {
        guard UserDefaults.standard.string(forKey: "FONDATION_RENDER_HOST_RELAUNCH") != nil,
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let dir = docs.appendingPathComponent("relaunch-mac", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Never reached: the renders read no status (refreshes: false).
        let store = FondationStoreViewModel(baseURL: URL(string: "http://studio:7480")!)
        let running = HostAppStatus(appRunning: true, keepReachable: true)
        let closed = HostAppStatus(appRunning: false, keepReachable: true)
        let states: [(String, HostRelaunchFlow.Step, HostAppStatus?, Int)] = [
            ("1-idle-app-running", .idle, running, 0),
            ("2-app-not-running", .idle, closed, 0),
            ("3-quitting", .quitting, running, 3),
            ("4-force-quitting", .forceKilling, running, 10),
            ("5-opening", .waitingForApp, closed, 14),
            ("6-app-relaunched", .done(.app, forced: true), running, 16),
            ("7-service-restarting", .reconnecting(.daemon), nil, 6),
            ("8-service-restarted", .done(.daemon, forced: false), running, 9),
            ("9-failed", .failed(.app, "Fondation did not open on the Mac."), closed, 31),
        ]
        for (name, step, status, elapsed) in states {
            let flow = HostRelaunchFlow()
            flow.showForDesign(step: step, status: status, elapsed: elapsed)
            let view = MobileHostControlSection(store: store, flow: flow, refreshes: false)
                .padding(.horizontal, MSMetrics.hig.hPad)
                .padding(.vertical, 20)
                .frame(width: 393)
                .background(MStyle.screen)
                .environment(\.colorScheme, .dark)
            write(view, to: dir.appendingPathComponent("ios-relaunch-mac-\(name).png"))
        }
        print("host relaunch renders written to \(dir.path)")
        exit(0)
    }

    private static func write(_ view: some View, to url: URL) {
        let r = ImageRenderer(content: view)
        r.scale = 3
        if let data = r.uiImage?.pngData() { try? data.write(to: url) }
    }
}
#endif
