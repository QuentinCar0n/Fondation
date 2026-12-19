import AppKit
import SwiftUI

// ── Menus natifs (NSMenu) du shell : heure des presets alignée à droite, archive en deux clics,
//    ouverture au clic sur le titre du thread et au clic droit. ──

struct SMItem {
    var title: String
    var icon: String? = nil
    /// Détail aligné à droite (heure de réveil des presets de snooze).
    var detail: String? = nil
    /// Raccourci affiché (glyphes T3, ex. "⇧⌘P").
    var shortcut: String? = nil
    var enabled = true
    var checked = false
    var destructive = false
    var separatorBefore = false
    /// Deuxième clic requis : le premier clic remplace le titre par `confirmTitle`, le second exécute.
    var confirmTitle: String? = nil
    var children: [SMItem]? = nil
    var action: (() -> Void)? = nil

    static func header(_ t: String) -> SMItem { SMItem(title: t, enabled: false) }
}

private final class SMTarget: NSObject {
    let fn: () -> Void
    init(_ fn: @escaping () -> Void) { self.fn = fn }
    @objc func run() { fn() }
}

@MainActor
enum ShellMenu {
    /// Ouvre le menu sous le pointeur (clic sur le titre du thread).
    static func popUpAtMouse(_ items: [SMItem]) {
        let p = NSEvent.mouseLocation
        // Rattaché à la vue de la fenêtre : le menu apparaît dans l'arbre Accessibility de l'app.
        if let w = NSApp.keyWindow ?? NSApp.mainWindow, let v = w.contentView {
            let inWin = w.convertPoint(fromScreen: NSPoint(x: p.x - 8, y: p.y - 12))
            build(items).popUp(positioning: nil, at: v.convert(inWin, from: nil), in: v)
        } else {
            build(items).popUp(positioning: nil, at: NSPoint(x: p.x - 8, y: p.y - 12), in: nil)
        }
    }

    static func build(_ items: [SMItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let font = NSFont.menuFont(ofSize: 0)
        // Colonne de droite commune aux items avec détail.
        let tab: CGFloat = items.compactMap { i -> CGFloat? in
            guard let d = i.detail else { return nil }
            let w1 = (i.title as NSString).size(withAttributes: [.font: font]).width
            let w2 = (d as NSString).size(withAttributes: [.font: font]).width
            return w1 + w2 + 48
        }.max() ?? 0
        for item in items {
            if item.separatorBefore && !menu.items.isEmpty { menu.addItem(.separator()) }
            let mi = NSMenuItem()
            mi.title = item.title
            mi.isEnabled = item.enabled
            mi.state = item.checked ? .on : .off
            if let icon = item.icon { mi.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
            if let d = item.detail {
                let ps = NSMutableParagraphStyle()
                ps.tabStops = [NSTextTab(textAlignment: .right, location: tab)]
                let s = NSMutableAttributedString(string: item.title + "\t", attributes: [.font: font, .paragraphStyle: ps])
                s.append(NSAttributedString(string: d, attributes: [.font: font, .paragraphStyle: ps, .foregroundColor: NSColor.secondaryLabelColor]))
                mi.attributedTitle = s
                mi.setAccessibilityLabel("\(item.title) \(d)")
            } else if item.destructive {
                mi.attributedTitle = NSAttributedString(string: item.title, attributes: [.font: font, .foregroundColor: NSColor.systemRed])
            }
            if let k = item.shortcut, let (key, mods) = parse(k) {
                mi.keyEquivalent = key
                mi.keyEquivalentModifierMask = mods
            }
            if let children = item.children {
                mi.submenu = build(children)
            } else if let confirm = item.confirmTitle, let action = item.action {
                let v = ConfirmMenuItemView(title: item.title, confirmTitle: confirm, icon: mi.image, action: action)
                mi.view = v
            } else if let action = item.action {
                let t = SMTarget(action)
                mi.target = t
                mi.action = #selector(SMTarget.run)
                mi.representedObject = t
            }
            menu.addItem(mi)
        }
        return menu
    }

    /// "⇧⌘P" -> ("p", [.shift, .command]) pour l'affichage du raccourci.
    static func parse(_ glyphs: String) -> (String, NSEvent.ModifierFlags)? {
        var mods: NSEvent.ModifierFlags = []
        var key = ""
        for ch in glyphs {
            switch ch {
            case "⌃": mods.insert(.control)
            case "⌥": mods.insert(.option)
            case "⇧": mods.insert(.shift)
            case "⌘": mods.insert(.command)
            default: key.append(ch)
            }
        }
        guard !key.isEmpty else { return nil }
        return (key.lowercased(), mods)
    }
}

/// Item de menu à confirmation T3 ("Archive thread" puis "Click again to archive") : le menu reste ouvert au premier clic.
final class ConfirmMenuItemView: NSView {
    private var armed = false
    private let title: String
    private let confirmTitle: String
    private let icon: NSImage?
    private let action: () -> Void
    private var hover = false
    private var tracking: NSTrackingArea?

    init(title: String, confirmTitle: String, icon: NSImage?, action: @escaping () -> Void) {
        self.title = title; self.confirmTitle = confirmTitle; self.icon = icon; self.action = action
        let w = max((title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width,
                    (confirmTitle as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width) + 60
        super.init(frame: NSRect(x: 0, y: 0, width: w, height: 22))
        autoresizingMask = [.width]
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(t); tracking = t
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
    override func mouseUp(with event: NSEvent) { press() }
    override func accessibilityPerformPress() -> Bool { press(); return true }

    private func press() {
        if armed {
            enclosingMenuItem?.menu?.cancelTracking()
            DispatchQueue.main.async { self.action() }
        } else {
            armed = true
            setAccessibilityLabel(confirmTitle)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 5, dy: 0)
        if hover {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
        }
        let color: NSColor = hover ? .white : (armed ? .systemRed : .labelColor)
        var x: CGFloat = 14
        if let icon {
            let img = icon.copy() as! NSImage
            img.isTemplate = true
            let ir = NSRect(x: x + 7, y: (bounds.height - 14) / 2, width: 14, height: 14)
            color.set()
            img.draw(in: ir, from: .zero, operation: .sourceOver, fraction: 1)
            if let ctx = NSGraphicsContext.current { ctx.compositingOperation = .sourceAtop; ir.fill(); ctx.compositingOperation = .sourceOver }
            x += 28
        } else { x += 8 }
        let s = (armed ? confirmTitle : title) as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: color]
        let h = s.size(withAttributes: attrs).height
        s.draw(at: NSPoint(x: x, y: (bounds.height - h) / 2), withAttributes: attrs)
    }
}

/// Capte le clic droit (et le contrôle-clic) d'une vue SwiftUI pour ouvrir un NSMenu ;
/// avec `onClick`, gère aussi le clic simple (menu sous la vue) et le double-clic.
struct ShellMenuArea: NSViewRepresentable {
    let items: () -> [SMItem]
    var onClick: (() -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil
    /// Clic simple : ouvre le menu sous la vue (titre du thread T3).
    var menuOnClick = false
    var accessibilityLabel: String? = nil

    func makeNSView(context: Context) -> AreaView { let v = AreaView(); update(v); return v }
    func updateNSView(_ v: AreaView, context: Context) { update(v) }
    private func update(_ v: AreaView) {
        v.items = items; v.onClick = onClick; v.onDoubleClick = onDoubleClick; v.menuOnClick = menuOnClick
        v.captureLeft = onClick != nil || onDoubleClick != nil || menuOnClick
        if let l = accessibilityLabel { v.setAccessibilityElement(true); v.setAccessibilityRole(.menuButton); v.setAccessibilityLabel(l) }
    }

    final class AreaView: NSView {
        var items: () -> [SMItem] = { [] }
        var onClick: (() -> Void)?
        var onDoubleClick: (() -> Void)?
        var menuOnClick = false
        var captureLeft = false
        private var pending: DispatchWorkItem?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let e = NSApp.currentEvent, frame.contains(point) else { return nil }
            switch e.type {
            case .rightMouseDown, .rightMouseUp: return self
            case .leftMouseDown, .leftMouseUp:
                if e.modifierFlags.contains(.control) { return self }
                return captureLeft ? self : nil
            default: return nil
            }
        }
        // Dans la barre de titre (en-tête du thread), le clic ne doit pas déplacer la fenêtre.
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func menu(for event: NSEvent) -> NSMenu? { ShellMenu.build(items()) }
        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { super.mouseDown(with: event); return }
            if event.clickCount >= 2 {
                pending?.cancel(); pending = nil
                onDoubleClick?()
                return
            }
            guard onDoubleClick != nil else { fire(); return }
            let w = DispatchWorkItem { [weak self] in self?.fire() }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: w)
        }
        private func fire() {
            pending = nil
            if menuOnClick {
                let m = ShellMenu.build(items())
                m.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4), in: self)
            } else {
                onClick?()
            }
        }
        override func accessibilityPerformPress() -> Bool { fire(); return true }
        override func accessibilityPerformShowMenu() -> Bool {
            let m = ShellMenu.build(items())
            m.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4), in: self)
            return true
        }
    }
}

/// Distingue clic simple et double-clic sur un bouton SwiftUI (titre du thread dans la barre de titre).
@MainActor
final class ShellClickTimer {
    static let shared = ShellClickTimer()
    private var pending: DispatchWorkItem?
    func click(single: @escaping () -> Void, double: @escaping () -> Void) {
        if let p = pending {
            p.cancel(); pending = nil
            double()
            return
        }
        let w = DispatchWorkItem { [weak self] in self?.pending = nil; single() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: w)
    }
}

/// Clic droit sur une zone survolée (barre de titre, où une NSView superposée ne reçoit pas les clics).
@MainActor
final class ShellRightClick {
    static let shared = ShellRightClick()
    var provider: (() -> [SMItem])?
    private var monitor: Any?
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown]) { [weak self] event in
            nonisolated(unsafe) let e = event
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let items = self?.provider?() else { return false }
                ShellMenu.popUpAtMouse(items)
                return true
            }
            return handled ? nil : e
        }
    }
}
