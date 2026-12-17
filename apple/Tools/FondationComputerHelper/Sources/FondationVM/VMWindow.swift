#if arch(arm64)
import AppKit
import Virtualization

/// The window of a running VM (`vm_show`): the guest's screen, keyboard and trackpad, used for
/// the guided guest setup and to watch a VM bot. One window per VM; showing it again brings it
/// to the front. Closing the window leaves the VM running; the window closes when the VM stops.
@MainActor
private var vmWindows: [ObjectIdentifier: NSWindow] = [:]

@MainActor
public func showVMWindow(_ vm: VZVirtualMachine, title: String) {
    let key = ObjectIdentifier(vm)
    if let window = vmWindows[key] {
        window.title = title
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return
    }
    let view = VZVirtualMachineView()
    view.virtualMachine = vm
    view.capturesSystemKeys = true
    view.automaticallyReconfiguresDisplay = false
    let size = NSSize(width: VZBackend.displayWidth / 2, height: VZBackend.displayHeight / 2)
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = title
    window.contentView = view
    window.contentAspectRatio = size
    window.isReleasedWhenClosed = false
    window.center()
    vmWindows[key] = window
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
}

/// Closes the window of `vm`, if shown (the VM stopped).
@MainActor
func closeVMWindow(_ vm: VZVirtualMachine) {
    guard let window = vmWindows.removeValue(forKey: ObjectIdentifier(vm)) else { return }
    (window.contentView as? VZVirtualMachineView)?.virtualMachine = nil
    window.close()
}
#endif
