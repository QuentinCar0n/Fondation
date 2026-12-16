// Drives a running copy of the Mac app through the accessibility API and real mouse events,
// without XCUITest. Used by mac-thread-details-check.sh; usable alone:
//
//   swiftc -O scripts/local/mac-ax.swift -o "$TMPDIR/mac-ax"
//   mac-ax <pid> dump [depth]                 every element: role|title|description|help|value|id frame
//   mac-ax <pid> press <text> [nth]           AXPress on the nth element whose line contains <text>
//   mac-ax <pid> frame <text> [nth]           prints "x y w h" of that element
//   mac-ax <pid> click <x> <y>                real click (the mouse glides there first)
//   mac-ax <pid> hover <x> <y>                real mouse move, gliding so hover tracking sees it
//   mac-ax <pid> esc                          Escape key (closes an open menu)
//   mac-ax <pid> move <x> <y>                 moves the app's first window
//
// Mouse and keyboard events go to the whole system: `click`, `hover` and `esc` bring the app to
// the front first and refuse when another app's window covers the point. Only point it at a copy
// of the app (own bundle id, throwaway daemon), never at the installed app.
import AppKit
import ApplicationServices

let args = CommandLine.arguments
guard args.count >= 3, let pid = pid_t(args[1]) else {
    print("usage: mac-ax <pid> dump|press|frame|click|hover|esc|move ...")
    exit(64)
}
let cmd = args[2]
let app = AXUIElementCreateApplication(pid)

func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
    var v: AnyObject?
    AXUIElementCopyAttributeValue(e, a as CFString, &v)
    return v
}
func str(_ e: AXUIElement, _ a: String) -> String { (attr(e, a) as? String) ?? "" }
func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func frame(_ e: AXUIElement) -> CGRect? {
    guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute) else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}
func line(_ e: AXUIElement) -> String {
    [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute, kAXIdentifierAttribute]
        .map { a in a == kAXValueAttribute ? ((attr(e, a) as? String) ?? "") : str(e, a) }
        .joined(separator: "|")
        .replacingOccurrences(of: "\n", with: " ")
}
func walk(_ e: AXUIElement, depth: Int, max: Int, visit: (AXUIElement, Int) -> Void) {
    visit(e, depth)
    guard depth < max else { return }
    for c in children(e) { walk(c, depth: depth + 1, max: max, visit: visit) }
}
func find(_ text: String, nth: Int) -> AXUIElement? {
    var found: [AXUIElement] = []
    walk(app, depth: 0, max: 80) { e, _ in if line(e).localizedCaseInsensitiveContains(text) { found.append(e) } }
    return found.count > nth ? found[nth] : nil
}

/// Brings the app forward and checks that the topmost window at `p` is the app's.
func ensureOnTop(_ p: CGPoint) {
    NSRunningApplication(processIdentifier: pid)?.activate()
    usleep(400_000)
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in windows {
        guard let b = w[kCGWindowBounds as String] as? [String: Double],
              CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(p) else { continue }
        let owner = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        if owner == pid { return }
        if layer > 0 { continue } // menu bar, status items, overlays above windows
        print("refused: \(w[kCGWindowOwnerName as String] ?? "another app") covers \(p)")
        exit(4)
    }
}

func glide(to p: CGPoint) {
    let start = CGEvent(source: nil)?.location ?? p
    for i in 1...25 {
        let t = Double(i) / 25
        let q = CGPoint(x: start.x + (p.x - start.x) * t, y: start.y + (p.y - start.y) * t)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(12_000)
    }
}

func point(_ i: Int) -> CGPoint { CGPoint(x: Double(args[i]) ?? 0, y: Double(args[i + 1]) ?? 0) }

switch cmd {
case "dump":
    let max = args.count > 3 ? Int(args[3]) ?? 60 : 60
    walk(app, depth: 0, max: max) { e, d in
        let f = frame(e).map { " \(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? ""
        print(String(repeating: " ", count: d) + line(e) + f)
    }
case "press", "frame":
    let nth = args.count > 4 ? Int(args[4]) ?? 0 : 0
    guard args.count > 3, let e = find(args[3], nth: nth) else { print("not found"); exit(2) }
    if cmd == "frame" {
        let f = frame(e) ?? .zero
        print(Int(f.minX), Int(f.minY), Int(f.width), Int(f.height))
    } else {
        let rc = AXUIElementPerformAction(e, kAXPressAction as CFString)
        print("AXPress", rc == .success ? "ok" : "error \(rc.rawValue)")
        if rc != .success { exit(5) }
    }
case "click", "hover":
    let p = point(3)
    ensureOnTop(p)
    glide(to: p)
    if cmd == "click" {
        usleep(200_000)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(80_000)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    print(cmd, Int(p.x), Int(p.y))
case "esc":
    NSRunningApplication(processIdentifier: pid)?.activate()
    usleep(200_000)
    for down in [true, false] {
        CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)?.post(tap: .cghidEventTap)
        usleep(30_000)
    }
case "move":
    var p = point(3)
    guard let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement], let w = windows.first,
          let v = AXValueCreate(.cgPoint, &p) else { exit(2) }
    print("move", AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) == .success ? "ok" : "error")
default:
    print("unknown command \(cmd)")
    exit(64)
}
