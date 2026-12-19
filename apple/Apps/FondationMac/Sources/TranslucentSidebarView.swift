import AppKit
import SwiftUI

/// Native macOS frosted transparent sidebar backing (`NSVisualEffectView(material: .sidebar)`).
struct TranslucentSidebarView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
