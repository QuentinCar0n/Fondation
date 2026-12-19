import AppKit
import CoreGraphics
import Foundation

/// A running app.
struct AppRef: Sendable, Equatable {
    var bundleId: String
    var pid: pid_t
}

/// One on-screen window from `CGWindowListCopyWindowInfo`.
struct WindowInfo: Sendable, Equatable {
    var id: CGWindowID
    var pid: pid_t
    /// Only readable with Screen Recording.
    var title: String?
    var frame: CGRect
    var layer: Int
}

/// Window server list. Thread safe, no permission needed (titles need Screen Recording).
enum WindowList {
    static func windows(onScreenOnly: Bool = true) -> [WindowInfo] {
        let options: CGWindowListOption =
            onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return raw.compactMap(parse)
    }

    static func window(id: CGWindowID) -> WindowInfo? {
        windows(onScreenOnly: false).first { $0.id == id }
    }

    static func parse(_ d: [String: Any]) -> WindowInfo? {
        guard let number = (d[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
            let pid = (d[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            let boundsDict = d[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
        else { return nil }
        let title = (d[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let layer = (d[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        return WindowInfo(id: number, pid: pid, title: title, frame: bounds, layer: layer)
    }
}

/// NSWorkspace side: running apps, the frontmost app, opening apps and files. Main actor,
/// like the rest of AppKit.
@MainActor
enum WorkspaceControl {
    static func frontmost() -> AppRef? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return ref(app)
    }

    /// The running app with this bundle ID, the active one first. Asks Launch Services
    /// each time (`runningApplications(withBundleIdentifier:)`), then falls back to a case
    /// insensitive scan of `NSWorkspace.runningApplications`, which only refreshes while a
    /// run loop turns.
    static func app(bundleId: String) -> AppRef? {
        var apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .filter { !$0.isTerminated }
        if apps.isEmpty {
            apps = NSWorkspace.shared.runningApplications.filter {
                !$0.isTerminated
                    && $0.bundleIdentifier?.caseInsensitiveCompare(bundleId) == .orderedSame
            }
        }
        return (apps.first { $0.isActive } ?? apps.first).flatMap(ref)
    }

    static func app(pid: pid_t) -> AppRef? {
        NSRunningApplication(processIdentifier: pid).flatMap(ref)
    }

    /// `app_list`: regular apps with their on-screen windows (layer 0). Window titles of a
    /// never captured app are left out.
    static func appList(neverCapture: [String]) -> JSONValue {
        let windows = WindowList.windows().filter { $0.layer == 0 }
        let byPid = Dictionary(grouping: windows, by: \.pid)
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        var apps: [JSONValue] = []
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && !app.isTerminated {
            guard let bundleId = app.bundleIdentifier else { continue }
            let hideTitles = NeverCapture.contains(bundleId, in: neverCapture)
            let wins: [JSONValue] = (byPid[app.processIdentifier] ?? []).map { w in
                var o: [String: JSONValue] = [
                    "windowId": .int(Int64(w.id)),
                    "frame": .array(
                        [w.frame.minX, w.frame.minY, w.frame.width, w.frame.height].map {
                            .double(Double($0))
                        }),
                ]
                if !hideTitles, let title = w.title { o["title"] = .string(title) }
                return .object(o)
            }
            apps.append(
                .object([
                    "bundleId": .string(bundleId),
                    "name": app.localizedName.map(JSONValue.string) ?? .null,
                    "pid": .int(Int64(app.processIdentifier)),
                    "active": .bool(app.isActive),
                    "hidden": .bool(app.isHidden),
                    "windows": .array(wins),
                ]))
        }
        return .object([
            "frontmost": frontmost.map(JSONValue.string) ?? .null,
            "apps": .array(apps),
        ])
    }

    /// `app_open`: an app by bundle ID, a file or app by absolute path, or a file with a
    /// given app. Activates what it opens.
    static func open(bundleId: String?, path: String?) async throws -> JSONValue {
        let workspace = NSWorkspace.shared
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        var appURL: URL?
        if let bundleId {
            guard let url = workspace.urlForApplication(withBundleIdentifier: bundleId) else {
                throw HelperFailure(.notFound, "app not found")
            }
            appURL = url
        }
        let opened: NSRunningApplication
        do {
            if let path {
                guard path.hasPrefix("/") else {
                    throw HelperFailure(.invalidArgs, "path must be absolute")
                }
                // No `fileExists` here: touching a protected folder (Desktop, Documents,
                // Downloads) from the helper could raise a Files and Folders prompt. A missing
                // file comes back as an NSWorkspace error, mapped to `not_found` below.
                let url = URL(fileURLWithPath: path)
                if let appURL {
                    opened = try await workspace.open(
                        [url], withApplicationAt: appURL, configuration: config)
                } else if url.pathExtension == "app" {
                    opened = try await workspace.openApplication(at: url, configuration: config)
                } else {
                    opened = try await workspace.open(url, configuration: config)
                }
            } else if let appURL {
                opened = try await workspace.openApplication(at: appURL, configuration: config)
            } else {
                throw HelperFailure(.invalidArgs, "bundleId or path required")
            }
        } catch let failure as HelperFailure {
            throw failure
        } catch {
            throw HelperFailure(.notFound, "could not open")
        }
        var out: [String: JSONValue] = ["pid": .int(Int64(opened.processIdentifier))]
        if let id = opened.bundleIdentifier { out["bundleId"] = .string(id) }
        return .object(out)
    }

    /// Pids of the running apps with these bundle IDs: the Launch Services query for each
    /// ID (exact, always fresh), plus a case-insensitive scan of `runningApplications`.
    static func runningPids(bundleIds: [String]) -> Set<pid_t> {
        var pids: Set<pid_t> = []
        for id in bundleIds {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id)
            where !app.isTerminated {
                pids.insert(app.processIdentifier)
            }
        }
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            if let id = app.bundleIdentifier, NeverCapture.contains(id, in: bundleIds) {
                pids.insert(app.processIdentifier)
            }
        }
        return pids
    }

    /// Drops `cache` whenever an app launches or quits (ScreenCaptureKit's content then
    /// changes). The two observers are registered once per process and fan out to the
    /// caches, which are held weakly. Delivery needs the main run loop (the helper app runs
    /// `NSApplication`); the never captured check in `ScreenCapture.capture` covers its
    /// absence.
    static func observeLaunches(_ cache: ContentCache) {
        caches.removeAll { $0.cache == nil }
        caches.append(WeakCache(cache: cache))
        guard launchObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ] {
            launchObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated {
                        for entry in caches { entry.cache?.invalidate() }
                    }
                })
        }
    }

    private struct WeakCache {
        weak var cache: ContentCache?
    }

    private static var caches: [WeakCache] = []
    private static var launchObservers: [any NSObjectProtocol] = []

    private static func ref(_ app: NSRunningApplication) -> AppRef? {
        guard let id = app.bundleIdentifier, !id.isEmpty else { return nil }
        return AppRef(bundleId: id, pid: app.processIdentifier)
    }
}
