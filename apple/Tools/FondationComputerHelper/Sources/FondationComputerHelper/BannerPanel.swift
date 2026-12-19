import AppKit
import ComputerHelperCore
import os

/// The on-screen banner: one panel at the top centre of the main screen, one row per bot with
/// a shown banner (`"<name> is in control"` + `Stop`, `"<name> is paused"` + `Resume`).
///
/// One panel rather than one per bot: a single window to place, to keep out of captures and
/// to show or hide, and since only one bot drives the screen at a time it usually holds one
/// row. The rows follow `HelperState` (polled every 200 ms on the main actor); the buttons
/// only set `stopRequested` / `resumeRequested`, which the daemon reads through `status`.
///
/// The window never takes the focus from the app a bot drives (non-activating, never key) and
/// is kept out of captures twice: `sharingType = .none`, and its window number in
/// `OwnWindows.shared`, which the capture code excludes.
@MainActor
final class BannerPanel: NSObject {
    static let refreshInterval: Duration = .milliseconds(200)
    static let topMargin: CGFloat = 6
    static let minWidth: CGFloat = 260
    static let maxWidth: CGFloat = 520

    private let state: HelperState
    private let panel: NSPanel
    private let stack = NSStackView()
    private var rows: [BannerRow] = []
    private var shownWindow: CGWindowID?
    private var poller: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "banner")

    init(state: HelperState) {
        self.state = state
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.minWidth, height: 40),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered,
            // Not deferred: the window number exists before the first show, so it is listed
            // in `OwnWindows` before any pixel reaches the screen.
            defer: false)
        super.init()
        configurePanel()
        // A display added, removed or rearranged: place the shown banner again.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.placeIfShown() }
        }
        poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    func close() {
        poller?.cancel()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        hide()
        panel.close()
    }

    private func configurePanel() {
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.sharingType = .none
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none

        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        panel.contentView = background
    }

    private func refresh() async {
        let next = await BannerModel.rows(state: state)
        guard next != rows else { return }
        let inPlace = !rows.isEmpty && BannerModel.sameLayout(rows, next)
        rows = next
        if rows.isEmpty {
            hide()
        } else if inPlace {
            updateInPlace()
            show()
        } else {
            rebuild()
            show()
        }
    }

    private func rebuild() {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, row) in rows.enumerated() {
            let title = NSTextField(labelWithString: row.title)
            title.font = .systemFont(ofSize: 13, weight: .medium)
            title.lineBreakMode = .byTruncatingTail
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            var views: [NSView] = [title]
            if row.action != nil {
                let button = FirstClickButton(
                    title: row.button, target: self, action: #selector(pressed(_:)))
                button.tag = index
                button.bezelStyle = .rounded
                button.controlSize = .small
                button.isEnabled = row.enabled
                button.setContentHuggingPriority(.required, for: .horizontal)
                views.append(button)
            }

            let line = NSStackView(views: views)
            line.orientation = .horizontal
            line.alignment = .centerY
            line.spacing = 12
            stack.addArrangedSubview(line)
        }
    }

    /// Same bots in the same order: new titles and button states without replacing the views,
    /// so a press the user is holding is not cancelled.
    private func updateInPlace() {
        for (row, view) in zip(rows, stack.arrangedSubviews) {
            let parts = (view as? NSStackView)?.arrangedSubviews ?? []
            guard parts.count == (row.action == nil ? 1 : 2),
                let title = parts.first as? NSTextField
            else {
                rebuild()
                return
            }
            title.stringValue = row.title
            if let button = parts.last as? NSButton {
                button.title = row.button
                button.isEnabled = row.enabled
            }
        }
    }

    @objc private func pressed(_ sender: NSButton) {
        // An event the helper posted (a bot click that landed here) never stops or resumes.
        let userData = NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData)
        guard BannerModel.shouldHandle(userData: userData) else {
            log.info("helper_banner_press_ignored")
            return
        }
        guard rows.indices.contains(sender.tag), let action = rows[sender.tag].action else {
            return
        }
        sender.isEnabled = false
        let state = self.state
        Task { @MainActor [weak self] in
            await BannerModel.perform(action, on: state)
            await self?.refresh()
        }
    }

    private func placeIfShown() {
        if shownWindow != nil { show() }
    }

    private func show() {
        let fitting = stack.fittingSize
        let width = min(max(fitting.width, Self.minWidth), Self.maxWidth)
        let screen = NSScreen.screens.first ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let origin = NSPoint(
                x: visible.midX - width / 2,
                y: visible.maxY - fitting.height - Self.topMargin)
            panel.setFrame(
                NSRect(origin: origin, size: NSSize(width: width, height: fitting.height)),
                display: true)
        }
        // Listed before it can be seen, so no capture taken meanwhile shows it.
        if shownWindow == nil, panel.windowNumber > 0 {
            let id = CGWindowID(panel.windowNumber)
            OwnWindows.shared.insert(id)
            shownWindow = id
        }
        panel.orderFrontRegardless()
    }

    private func hide() {
        panel.orderOut(nil)
        if let id = shownWindow {
            OwnWindows.shared.remove(id)
            shownWindow = nil
        }
    }
}

/// Answers the first click even though the banner is never the key window.
private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
