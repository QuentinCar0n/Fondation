import UIKit

/// What covers the root of the app: Settings, a Git page, the palette, the Welcome screen, and what a chat
/// itself has open. A shortcut, a link or a notification closes them first: the chat it opens showed up
/// under the sheet, out of sight, with its microphone on (#3).
@MainActor
enum MobileRootSheets {
    /// UIKit's side. The caller also clears the bindings of its own sheets, so none comes back.
    static func dismissPresented() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            guard let root = scene.keyWindow?.rootViewController, root.presentedViewController != nil else { continue }
            root.dismiss(animated: true)
        }
    }
}
