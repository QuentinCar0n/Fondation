import AppKit
import CoreGraphics

/// The active displays for the hello event: the main display first, then the others by ID
/// (`ScreenCapture.orderedDisplays`), sizes in points, names from `NSScreen`. No permission
/// needed.
@MainActor
enum DesktopDisplays {
    static func current() -> [DesktopDisplay] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                names[number.uint32Value] = screen.localizedName
            }
        }
        let main = CGMainDisplayID()
        return ScreenCapture.orderedDisplays(Array(ids.prefix(Int(count))), main: main).map { id in
            let bounds = CGDisplayBounds(id)
            return DesktopDisplay(
                id: id, name: names[id] ?? "Display \(id)", width: Int(bounds.width.rounded()),
                height: Int(bounds.height.rounded()), main: id == main)
        }
    }

    static func permissions() -> DesktopPermissions {
        DesktopPermissions(
            screenRecording: Permissions.screenRecording, accessibility: Permissions.accessibility)
    }
}
