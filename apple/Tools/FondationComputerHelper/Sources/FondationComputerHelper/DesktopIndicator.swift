import AppKit
import ComputerHelperCore

/// The remote desktop's Mac side UI (`DesktopUI`): the consent panels and the menu bar
/// indicator. The indicator is an `NSStatusItem` shown while any session is live, its menu
/// listing the connected devices with "Stop all" (spec 2026-12-16 sections 4 and 7).
@MainActor
final class DesktopIndicator: NSObject, DesktopUI {
    private let stopAll: @MainActor () -> Void
    private var item: NSStatusItem?
    private var model = DesktopIndicatorModel(sessions: [])
    private var consents: [DesktopConsentPanel] = []

    init(stopAll: @escaping @MainActor () -> Void) {
        self.stopAll = stopAll
    }

    func close() {
        for panel in consents { panel.cancel() }
        consents = []
        hide()
    }

    // MARK: DesktopUI

    func askConsent(
        session: String, device: String, timeout: Duration, canAlways: Bool,
        answer: @escaping @MainActor (DesktopConsentAnswer) -> Void
    ) {
        let panel = DesktopConsentPanel(
            session: session, device: device, timeout: timeout, canAlways: canAlways, slot: consents.count
        ) { [weak self] result in
            self?.consents.removeAll { $0.session == session }
            answer(result)
        }
        consents.append(panel)
    }

    func cancelConsent(session: String) {
        for panel in consents where panel.session == session { panel.cancel() }
        consents.removeAll { $0.session == session }
    }

    func showSessions(_ model: DesktopIndicatorModel) {
        guard model != self.model || (model.visible && item == nil) else { return }
        self.model = model
        guard model.visible else {
            hide()
            return
        }
        let item = self.item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "rectangle.inset.filled.and.person.filled",
                accessibilityDescription: model.title)
                ?? NSImage(systemSymbolName: "display", accessibilityDescription: model.title)
            button.toolTip = model.title
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem(title: model.title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for device in model.devices {
            let line = NSMenuItem(title: device, action: nil, keyEquivalent: "")
            line.isEnabled = false
            line.indentationLevel = 1
            menu.addItem(line)
        }
        menu.addItem(.separator())
        let stop = NSMenuItem(
            title: DesktopIndicatorModel.stopAllTitle, action: #selector(stopPressed), keyEquivalent: "")
        stop.target = self
        menu.addItem(stop)
        item.menu = menu
    }

    @objc private func stopPressed() {
        stopAll()
    }

    private func hide() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }
}
