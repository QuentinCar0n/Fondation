import AppKit
import ComputerHelperCore
import os

/// The remote desktop consent request (spec 2026-12-16 section 4): "<device> wants to control
/// this Mac" with Allow and Deny, auto deny at the timeout. A floating panel that never
/// activates the helper nor takes the focus from the app in front, at the top centre of the
/// main screen below the bot banner.
///
/// Kept out of the video (`sharingType = .none`, listed in `OwnWindows`), and a press that
/// carries a posted event marker (remote desktop input or a bot's click) is ignored: only a
/// person at the Mac can allow a new viewer.
@MainActor
final class DesktopConsentPanel: NSObject {
    static let width: CGFloat = 360
    static let topMargin: CGFloat = 60

    let session: String
    private let panel: NSPanel
    private let answer: @MainActor (Bool) -> Void
    private var answered = false
    private var timer: Task<Void, Never>?
    private var windowId: CGWindowID?
    private let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "desktop")

    init(
        session: String, device: String, timeout: Duration, slot: Int,
        answer: @escaping @MainActor (Bool) -> Void
    ) {
        self.session = session
        self.answer = answer
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 96),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        super.init()
        configure(device: device)
        place(slot: slot)
        if panel.windowNumber > 0 {
            let id = CGWindowID(panel.windowNumber)
            OwnWindows.shared.insert(id)
            windowId = id
        }
        panel.orderFrontRegardless()
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.finish(false)
        }
    }

    /// Closes without answering (the controller answered already).
    func cancel() {
        answered = true
        close()
    }

    private func configure(device: String) {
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
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true

        let title = NSTextField(labelWithString: DesktopIndicatorModel.consentMessage(device: device))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        let detail = NSTextField(labelWithString: "Fondation remote desktop: screen, pointer and keyboard.")
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor

        let deny = ConsentButton(title: "Deny", target: self, action: #selector(denyPressed))
        deny.bezelStyle = .rounded
        let allow = ConsentButton(title: "Allow", target: self, action: #selector(allowPressed))
        allow.bezelStyle = .rounded
        let buttons = NSStackView(views: [NSView(), deny, allow])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [title, detail, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
        ])
        panel.contentView = background
    }

    private func place(slot: Int) {
        let height = panel.contentView?.fittingSize.height ?? 96
        let screen = NSScreen.screens.first ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let y = visible.maxY - Self.topMargin - height - CGFloat(slot) * (height + 8)
        panel.setFrame(
            NSRect(x: visible.midX - Self.width / 2, y: y, width: Self.width, height: height),
            display: true)
    }

    @objc private func allowPressed() { pressed(true) }
    @objc private func denyPressed() { pressed(false) }

    private func pressed(_ granted: Bool) {
        if let userData = NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData),
            DesktopInputMarker.isRemote(userData) || EventMarker.isOwn(userData)
        {
            log.info("desktop_consent_press_ignored")
            return
        }
        finish(granted)
    }

    private func finish(_ granted: Bool) {
        guard !answered else { return }
        answered = true
        close()
        answer(granted)
    }

    private func close() {
        timer?.cancel()
        panel.orderOut(nil)
        panel.close()
        if let windowId {
            OwnWindows.shared.remove(windowId)
            self.windowId = nil
        }
    }
}

/// Answers the first click even though the panel is never the key window.
private final class ConsentButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
