import AppKit
import ComputerHelperCore
import os

/// The remote desktop request (spec 2026-12-16 section 4): "<device> wants to control this Mac"
/// with Allow once, Always allow (a Fondation Connect device, remembered on the Mac) and Deny,
/// and a countdown to the timeout. The same request also shows as a notification and a banner
/// in the Mac app: the first answer wins and the daemon closes the others (`consent_cancel`).
/// A floating panel that never activates the helper nor takes the focus from the app in front,
/// at the top centre of the main screen below the bot banner, on every Space and above full
/// screen apps, with a short sound so it is not missed.
///
/// Kept out of the video (`sharingType = .none`, listed in `OwnWindows`), and a press that
/// carries a posted event marker (remote desktop input or a bot's click) is ignored: only a
/// person at the Mac can allow a new viewer.
@MainActor
final class DesktopConsentPanel: NSObject {
    static let width: CGFloat = 400
    static let topMargin: CGFloat = 60

    let session: String
    private let panel: NSPanel
    private let answer: @MainActor (DesktopConsentAnswer) -> Void
    private var answered = false
    private var timer: Task<Void, Never>?
    private let deadline: ContinuousClock.Instant
    private let countdown = NSTextField(labelWithString: "")
    private var windowId: CGWindowID?
    private let log = Logger(subsystem: "com.ultra.fondation.computer-helper", category: "desktop")

    init(
        session: String, device: String, timeout: Duration, canAlways: Bool, slot: Int,
        answer: @escaping @MainActor (DesktopConsentAnswer) -> Void
    ) {
        self.session = session
        self.answer = answer
        deadline = .now + timeout
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 112),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        super.init()
        configure(device: device, canAlways: canAlways)
        place(slot: slot)
        if panel.windowNumber > 0 {
            let id = CGWindowID(panel.windowNumber)
            OwnWindows.shared.insert(id)
            windowId = id
        }
        panel.orderFrontRegardless()
        NSSound(named: "Glass")?.play()
        tick()
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if ContinuousClock.now >= self.deadline {
                    self.finish(.timeout)
                    return
                }
                self.tick()
            }
        }
    }

    /// "Expires in 1:42".
    private func tick() {
        let left: Duration = max(.zero, deadline - ContinuousClock.now)
        let seconds = Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18
        let s = Int(seconds.rounded(.up))
        countdown.stringValue = "Expires in \(s / 60):" + String(format: "%02d", s % 60)
    }

    /// Closes without answering (the controller answered already).
    func cancel() {
        answered = true
        close()
    }

    private func configure(device: String, canAlways: Bool) {
        // Above full screen apps and on every Space: a request nobody sees is a request denied.
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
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

        let icon = NSImageView(
            image: NSImage(
                systemSymbolName: "rectangle.inset.filled.and.person.filled",
                accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        icon.contentTintColor = .controlAccentColor
        let title = NSTextField(labelWithString: DesktopIndicatorModel.consentMessage(device: device))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        let header = NSStackView(views: [icon, title])
        header.orientation = .horizontal
        header.spacing = 7
        let detail = NSTextField(
            labelWithString: "Screen, pointer and keyboard, through Fondation remote desktop.")
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        countdown.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countdown.textColor = .tertiaryLabelColor

        let deny = ConsentButton(title: "Not now", target: self, action: #selector(denyPressed))
        deny.bezelStyle = .rounded
        let once = ConsentButton(title: "Allow once", target: self, action: #selector(oncePressed))
        once.bezelStyle = .rounded
        var row: [NSView] = [countdown, NSView(), deny, once]
        if canAlways {
            let always = ConsentButton(title: "Always allow", target: self, action: #selector(alwaysPressed))
            always.bezelStyle = .rounded
            always.keyEquivalent = "\r"
            row.append(always)
        } else {
            once.keyEquivalent = "\r"
        }
        let buttons = NSStackView(views: row)
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [header, detail, buttons])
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

    @objc private func oncePressed() { pressed(.allowOnce) }
    @objc private func alwaysPressed() { pressed(.always) }
    @objc private func denyPressed() { pressed(.deny) }

    private func pressed(_ result: DesktopConsentAnswer) {
        if let userData = NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData),
            DesktopInputMarker.isRemote(userData) || EventMarker.isOwn(userData)
        {
            log.info("desktop_consent_press_ignored")
            return
        }
        finish(result)
    }

    private func finish(_ result: DesktopConsentAnswer) {
        guard !answered else { return }
        answered = true
        close()
        answer(result)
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
