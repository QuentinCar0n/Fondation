// Drives a running copy of the Mac app through the accessibility API and real mouse and key
// events, without XCUITest. Used by mac-thread-details-check.sh and the E2E user bench
// (scripts/e2e-user/CONTRACT.md, section 3); usable alone:
//
//   swiftc -O scripts/local/mac-ax.swift -o "$TMPDIR/mac-ax"
//   mac-ax <pid> dump [depth]                 every element: role|title|description|help|value|id frame
//   mac-ax <pid> press <text> [nth]           AXPress on the nth element matching <text>
//   mac-ax <pid> frame <text> [nth]           prints "x y w h" of that element
//   mac-ax <pid> click <x> <y>                real click (the mouse glides there first)
//   mac-ax <pid> hover <x> <y>                real mouse move, gliding so hover tracking sees it
//   mac-ax <pid> esc                          Escape key (closes an open menu)
//   mac-ax <pid> resize <w> <h>              resizes the app's first window
//   mac-ax <pid> move <x> <y>                 moves the app's first window
//   mac-ax <pid> type <text> <string>         focuses the element (AXFocused, else a click), types with real key events
//   mac-ax <pid> setvalue <text> <string>     sets AXValue directly (fast path for long pastes)
//   mac-ax <pid> key <combo>                  real key events: return, esc, cmd+return, cmd+n, shift+tab, up...
//   mac-ax <pid> wait <text> <timeout_ms>     polls until an element matches; prints elapsed ms; exit 2 on timeout
//   mac-ax <pid> gone <text> <timeout_ms>     polls until nothing matches; prints elapsed ms; exit 2 on timeout
//   mac-ax <pid> value <text> [nth]           prints the element's AXValue (or its title)
//   mac-ax <pid> count <text>                 prints the number of matching elements
//   mac-ax <pid> windowid [onscreen]          prints the CGWindowID of the app's largest window (screencapture -l)
//   mac-ax <pid> windowid menu                prints the CGWindowID of the menu that is open
//   mac-ax <pid> fullscreen <timeout_ms>      waits for a window of the app that covers a whole display; prints its
//                                             CGWindowID; exit 2 on timeout
//   mac-ax <pid> serve                        one JSON command per stdin line ({"cmd":"press","args":["=fd.x"]}),
//                                             one JSON answer per line: {"ok":true,"ms":12,"value":"..."} or
//                                             {"ok":false,"ms":3,"code":2,"error":"not found"}; never exits on an error
//
// <text> starting with `=` matches the AX identifier exactly (`=fd.composer.send`); any other text
// matches every element whose dump line contains it (case insensitive).
//
// Key combos: modifiers cmd, shift, option (alt), ctrl joined with `+` to one key: return (enter),
// esc, tab, space, delete (backspace), forwarddelete, up, down, left, right, home, end, pageup,
// pagedown, f1-f12, a letter, a digit or one of - = [ ] ; ' , . / \ `.
//
// Mouse and keyboard events go to the whole system: `click`, `hover`, `esc`, `type` and `key` bring
// the app to the front first; `click` and `hover` refuse when another app's window covers the point.
// Only point it at a copy of the app (own bundle id, throwaway daemon), never at the installed app.
import AppKit
import ApplicationServices

let argv = CommandLine.arguments
guard argv.count >= 3, let pid = pid_t(argv[1]) else {
    print("usage: mac-ax <pid> dump|press|frame|click|hover|esc|move|type|setvalue|key|wait|gone|value|count|windowid|serve ...")
    exit(64)
}
let app = AXUIElementCreateApplication(pid)

/// A failed command: exit code (CLI) and message.
struct Failure: Error {
    let code: Int32
    let message: String
}

// MARK: - Accessibility tree

func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
    var v: AnyObject?
    AXUIElementCopyAttributeValue(e, a as CFString, &v)
    return v
}
func str(_ e: AXUIElement, _ a: String) -> String { (attr(e, a) as? String) ?? "" }
func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func frame(_ e: AXUIElement) -> CGRect? {
    // Checked casts: an element going away mid-walk can answer with something else (a forced cast trapped).
    guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}
/// Int of a coordinate; NaN or infinite (some offscreen elements) gives 0 instead of trapping.
func n(_ v: CGFloat) -> Int { v.isFinite && abs(v) < 1e9 ? Int(v) : 0 }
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
func matches(_ e: AXUIElement, _ text: String) -> Bool {
    if text.hasPrefix("=") { return str(e, kAXIdentifierAttribute) == String(text.dropFirst()) }
    return line(e).localizedCaseInsensitiveContains(text)
}
/// Every matching element once: SwiftUI can list the same element under two parents.
func findAll(_ text: String) -> [AXUIElement] {
    var found: [AXUIElement] = []
    var seen: [CFHashCode: [AXUIElement]] = [:]
    walk(app, depth: 0, max: 80) { e, _ in
        guard matches(e, text) else { return }
        let h = CFHash(e)
        if seen[h, default: []].contains(where: { CFEqual($0, e) }) { return }
        seen[h, default: []].append(e)
        found.append(e)
    }
    return found
}
func find(_ text: String, nth: Int) -> AXUIElement? {
    let found = findAll(text)
    return found.count > nth ? found[nth] : nil
}
func element(_ a: [String], _ i: Int, nthAt: Int? = nil) throws -> AXUIElement {
    guard a.count > i else { throw Failure(code: 64, message: "missing <text>") }
    let nth = nthAt.flatMap { a.count > $0 ? Int(a[$0]) : nil } ?? 0
    guard let e = find(a[i], nth: nth) else { throw Failure(code: 2, message: "not found") }
    return e
}
/// AXValue as text (strings, numbers, booleans), else the title.
func valueText(_ e: AXUIElement) -> String {
    switch attr(e, kAXValueAttribute) {
    case let s as String: return s
    case let n as NSNumber: return n.stringValue
    case let a as NSAttributedString: return a.string
    default: return str(e, kAXTitleAttribute)
    }
}

// MARK: - Events

func activate() {
    // A scenario can hide the app (cmd+h, C5): unhide before bringing it forward.
    NSRunningApplication(processIdentifier: pid)?.unhide()
    NSRunningApplication(processIdentifier: pid)?.activate()
    usleep(200_000)
}

/// Brings the app forward and checks that it has the keyboard: key events go to the front app, so
/// with another app in front they would type there. Tries for 2 s, then refuses.
func activateForKeys() throws {
    activate()
    for i in 0..<10 {
        if frontPid() == pid { return }
        if i % 3 == 2 { NSRunningApplication(processIdentifier: pid)?.activate() }
        usleep(200_000)
    }
    let other = frontPid().flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "another app"
    throw Failure(code: 4, message: "refused: \(other) is in front, the keys would go there")
}
func frontPid() -> pid_t? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &v) == .success,
          let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    var p: pid_t = 0
    return AXUIElementGetPid(v as! AXUIElement, &p) == .success ? p : nil
}

/// Brings the app forward and checks that the topmost window at `p` is the app's.
func ensureOnTop(_ p: CGPoint) throws {
    NSRunningApplication(processIdentifier: pid)?.unhide()
    NSRunningApplication(processIdentifier: pid)?.activate()
    usleep(400_000)
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in windows {
        guard let b = w[kCGWindowBounds as String] as? [String: Double],
              CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(p) else { continue }
        let owner = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        if owner == pid { return }
        // A question of the system, such as "out of application memory", takes the click without a word.
        if layer > 0, w[kCGWindowOwnerName as String] as? String != "loginwindow" { continue } // menu bar, overlays
        throw Failure(code: 4, message: "refused: \(w[kCGWindowOwnerName as String] ?? "another app") covers \(p)")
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

func click(_ p: CGPoint) throws {
    try ensureOnTop(p)
    glide(to: p)
    usleep(200_000)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(80_000)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
}

/// A right click, sent as events: AXShowMenu would hold the caller until the menu closes.
func rightClick(_ p: CGPoint) throws {
    try ensureOnTop(p)
    glide(to: p)
    usleep(200_000)
    CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right)?.post(tap: .cghidEventTap)
    usleep(80_000)
    CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right)?.post(tap: .cghidEventTap)
}

let keyCodes: [String: CGKeyCode] = {
    var m: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "esc": 53, "escape": 53, "tab": 48, "space": 49,
        "delete": 51, "backspace": 51, "forwarddelete": 117,
        "up": 126, "down": 125, "left": 123, "right": 124,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
        "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
        "=": 24, "-": 27, "]": 30, "[": 33, "'": 39, ";": 41, "\\": 42, ",": 43, "/": 44, ".": 47, "`": 50,
    ]
    let f: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    for (i, c) in f.enumerated() { m["f\(i + 1)"] = c }
    return m
}()

func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
        usleep(30_000)
    }
}

func key(_ combo: String) throws {
    var flags: CGEventFlags = []
    var code: CGKeyCode?
    // "cmd++" would split badly: a trailing "+" key is not supported; use "=" with shift instead.
    for part in combo.lowercased().split(separator: "+").map(String.init) {
        switch part {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "option", "opt", "alt": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default:
            guard code == nil, let c = keyCodes[part] else { throw Failure(code: 64, message: "unknown key combo \(combo)") }
            code = c
        }
    }
    guard let code else { throw Failure(code: 64, message: "no key in \(combo)") }
    try activateForKeys()
    postKey(code, flags: flags)
}

/// Types `text` with real key events carrying the characters (any script, emoji included).
func typeText(_ text: String) {
    for ch in text {
        if ch == "\n" || ch == "\r" { postKey(36, flags: []); continue }
        let units = Array(String(ch).utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            units.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
            // No modifier: a nil source can carry the state of the previous combo (cmd+n, then the
            // "k" of "keyboard" read as cmd+k opened the palette in G4).
            e?.flags = []
            e?.post(tap: .cghidEventTap)
            usleep(8_000)
        }
    }
}

func point(_ a: [String], _ i: Int) throws -> CGPoint {
    guard a.count > i + 1, let x = Double(a[i]), let y = Double(a[i + 1]) else { throw Failure(code: 64, message: "need <x> <y>") }
    return CGPoint(x: x, y: y)
}

func poll(_ timeoutMs: Int, until: () -> Bool) throws -> String {
    let start = Date()
    while true {
        if until() { return String(Int(Date().timeIntervalSince(start) * 1000)) }
        if Date().timeIntervalSince(start) * 1000 >= Double(timeoutMs) {
            throw Failure(code: 2, message: "timeout after \(timeoutMs) ms")
        }
        usleep(100_000)
    }
}

// MARK: - Commands

/// Runs one command (`a[0]` is the command) and returns what it prints.
func run(_ a: [String]) throws -> String {
    guard let cmd = a.first else { throw Failure(code: 64, message: "missing command") }
    switch cmd {
    case "dump":
        let max = a.count > 1 ? Int(a[1]) ?? 60 : 60
        var out: [String] = []
        walk(app, depth: 0, max: max) { e, d in
            let f = frame(e).map { " \(n($0.minX)),\(n($0.minY)) \(n($0.width))x\(n($0.height))" } ?? ""
            out.append(String(repeating: " ", count: d) + line(e) + f)
        }
        return out.joined(separator: "\n")
    case "frame":
        let f = frame(try element(a, 1, nthAt: 2)) ?? .zero
        return "\(n(f.minX)) \(n(f.minY)) \(n(f.width)) \(n(f.height))"
    case "press":
        let rc = AXUIElementPerformAction(try element(a, 1, nthAt: 2), kAXPressAction as CFString)
        guard rc == .success else { throw Failure(code: 5, message: "AXPress error \(rc.rawValue)") }
        return "AXPress ok"
    case "click", "hover":
        let p = try point(a, 1)
        if cmd == "click" { try click(p) } else { try ensureOnTop(p); glide(to: p) }
        return "\(cmd) \(Int(p.x)) \(Int(p.y))"
    case "rightclick":
        let p = try point(a, 1)
        try rightClick(p)
        return "rightclick \(Int(p.x)) \(Int(p.y))"
    case "esc":
        try activateForKeys()
        postKey(53, flags: [])
        return "" // prints nothing, as before
    case "move":
        var p = try point(a, 1)
        guard let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement], let w = windows.first,
              let v = AXValueCreate(.cgPoint, &p) else { throw Failure(code: 2, message: "no window") }
        guard AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) == .success else {
            throw Failure(code: 5, message: "move error")
        }
        return "move ok"
    case "resize":
        // Bench: a wide window, so the composer is not collapsed and the inspector fits.
        var sz = CGSize(width: Double(a.count > 1 ? a[1] : "1440") ?? 1440, height: Double(a.count > 2 ? a[2] : "900") ?? 900)
        guard let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement], let w = windows.first,
              let v = AXValueCreate(.cgSize, &sz) else { throw Failure(code: 2, message: "no window") }
        guard AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) == .success else {
            throw Failure(code: 5, message: "resize error")
        }
        return "resize ok"
    case "type":
        guard a.count > 2 else { throw Failure(code: 64, message: "usage: type <text> <string>") }
        let e = try element(a, 1)
        try activateForKeys()
        if AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) != .success
            || (attr(e, kAXFocusedAttribute) as? Bool) != true {
            guard let f = frame(e) else { throw Failure(code: 5, message: "cannot focus: no frame") }
            try click(CGPoint(x: f.midX, y: f.midY))
        }
        // SwiftUI makes the field first responder a moment after AXFocused: typing at once lost
        // the first characters ("once from mac" arrived as "from mac").
        usleep(400_000)
        typeText(a[2])
        return "typed \(a[2].count)"
    case "setvalue":
        guard a.count > 2 else { throw Failure(code: 64, message: "usage: setvalue <text> <string>") }
        let rc = AXUIElementSetAttributeValue(try element(a, 1), kAXValueAttribute as CFString, a[2] as CFString)
        guard rc == .success else { throw Failure(code: 5, message: "AXValue error \(rc.rawValue)") }
        return "setvalue ok"
    case "key":
        guard a.count > 1 else { throw Failure(code: 64, message: "usage: key <combo>") }
        try key(a[1])
        return "key \(a[1])"
    case "wait", "gone":
        guard a.count > 2, let ms = Int(a[2]) else { throw Failure(code: 64, message: "usage: \(cmd) <text> <timeout_ms>") }
        return try poll(ms) { findAll(a[1]).isEmpty == (cmd == "gone") }
    case "value":
        return valueText(try element(a, 1, nthAt: 2))
    case "count":
        guard a.count > 1 else { throw Failure(code: 64, message: "usage: count <text>") }
        return String(findAll(a[1]).count)
    case "scrollprobe":
        // Scroll a list up in fixed wheel steps and measure how far each visible message moved
        // (matched by its AX value, the item id). A steady scroll moves every row by the same
        // amount each step; a row added or resized above the reader shows as a jump.
        // usage: scrollprobe <container> <steps> <dy>; prints "max_jump=<pt> steps=<n> moves=<...>".
        guard a.count > 3, let steps = Int(a[2]), let dy = Int(a[3]) else { throw Failure(code: 64, message: "usage: scrollprobe <container> <steps> <dy>") }
        guard let view = find(a[1], nth: 0), let box = frame(view) else { throw Failure(code: 2, message: "not found") }
        let center = CGPoint(x: box.midX, y: box.minY + box.height * 0.4)
        try ensureOnTop(center)
        glide(to: center)
        usleep(300_000)
        // Rows are matched by AX element identity (a message group keeps its element while it lives).
        func rows() -> [(AXUIElement, CGFloat)] {
            var out: [(AXUIElement, CGFloat)] = []
            for id in ["=fd.message.user", "=fd.message.assistant"] {
                for e in findAll(id) {
                    guard let f = frame(e), f.height > 0, f.minY > box.minY + 20, f.minY < box.maxY - 220 else { continue }
                    out.append((e, f.minY))
                }
            }
            return out
        }
        func median(_ xs: [CGFloat]) -> CGFloat {
            let s = xs.sorted()
            return s.isEmpty ? 0 : s[s.count / 2]
        }
        var before = rows()
        var stepMoves: [CGFloat] = []
        var inStepJump: CGFloat = 0
        for _ in 0..<steps {
            // Four small wheel events, like a trackpad swipe, in pixels.
            for _ in 0..<4 {
                CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(dy / 4), wheel2: 0, wheel3: 0)?
                    .post(tap: .cghidEventTap)
                usleep(16_000)
            }
            usleep(450_000)
            let after = rows()
            let moves = before.compactMap { e, y in after.first(where: { CFEqual($0.0, e) }).map { $0.1 - y } }
            if !moves.isEmpty {
                let m = median(moves)
                stepMoves.append(m)
                inStepJump = max(inStepJump, moves.map { abs($0 - m) }.max() ?? 0)
            }
            before = after
        }
        // Steps that moved (the top of the list stops the scroll): each should move like the others.
        let moving = stepMoves.filter { $0 > CGFloat(dy) / 4 }
        let typical = median(moving)
        let acrossJump = moving.map { abs($0 - typical) }.max() ?? 0
        let jump = max(inStepJump, acrossJump)
        return "max_jump=\(n(jump)) steps=\(moving.count) moves=\(stepMoves.map { String(n($0)) }.joined(separator: ","))"
    case "wheel":
        // The same scroll as a finger that does not stop, with nothing asked of the app meanwhile: its frames are
        // counted (MacFrameProbe). dy over 0 goes to older messages. usage: wheel <container> <events> <dy>
        guard a.count > 3, let events = Int(a[2]), let dy = Int32(a[3]) else { throw Failure(code: 64, message: "usage: wheel <container> <events> <dy>") }
        guard let view = find(a[1], nth: 0), let box = frame(view) else { throw Failure(code: 2, message: "not found") }
        let center = CGPoint(x: box.midX, y: box.minY + box.height * 0.4)
        try ensureOnTop(center)
        glide(to: center)
        usleep(600_000)
        for _ in 0..<events {
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
            usleep(8_000)
        }
        return "wheel \(events) x \(dy)"
    case "windowid":
        // The largest on-screen window of the app. The first window in the list was sometimes a
        // hidden 500x500 one (SwiftUI keeps windows that are not shown): every capture of it was white.
        let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        func area(_ w: [String: Any]) -> Double {
            let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
            return (b["Width"] ?? 0) * (b["Height"] ?? 0)
        }
        let mine = windows.filter {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
                && (($0[kCGWindowBounds as String] as? [String: Double])?["Height"] ?? 0) > 100
        }
        // `windowid menu`: a menu is a window of its own, on the level of the pop-up menus.
        if a.count > 1, a[1] == "menu" {
            let menus = windows.filter {
                ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowIsOnscreen as String] as? Bool) == true
                    && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.popUpMenuWindow))
            }
            guard let id = menus.max(by: { area($0) < area($1) })?[kCGWindowNumber as String] as? Int else { throw Failure(code: 2, message: "no menu on screen") }
            return String(id)
        }
        let onScreen = mine.filter { ($0[kCGWindowIsOnscreen as String] as? Bool) == true }
        // `windowid onscreen`: an on-screen window or nothing (captures), never a hidden one.
        if a.count > 1, a[1] == "onscreen", onScreen.isEmpty { throw Failure(code: 2, message: "no window on screen") }
        guard let w = (onScreen.isEmpty ? mine : onScreen).max(by: { area($0) < area($1) }),
              let id = w[kCGWindowNumber as String] as? Int else { throw Failure(code: 2, message: "no window") }
        return String(id)
    case "fullscreen":
        guard a.count > 1, let ms = Int(a[1]) else { throw Failure(code: 64, message: "usage: fullscreen <timeout_ms>") }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let displays = ids.prefix(Int(count)).map(CGDisplayBounds)
        var found: Int?
        // Whatever its level: the player of the system has a window of its own for the full screen.
        _ = try poll(ms) {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            found = windows.first {
                guard ($0[kCGWindowOwnerPID as String] as? pid_t) == pid, let b = $0[kCGWindowBounds as String] as? [String: Double] else { return false }
                return displays.contains(CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0))
            }?[kCGWindowNumber as String] as? Int
            return found != nil
        }
        return String(found ?? 0)
    default:
        throw Failure(code: 64, message: "unknown command \(cmd)")
    }
}

// MARK: - Entry

func jsonLine(_ o: [String: Any]) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else {
        return #"{"ok":false,"error":"encoding"}"#
    }
    return s
}

if argv[2] == "serve" {
    setvbuf(stdout, nil, _IOLBF, 0)
    while let raw = readLine(strippingNewline: true) {
        let input = raw.trimmingCharacters(in: .whitespaces)
        if input.isEmpty { continue }
        let start = Date()
        var answer: [String: Any]
        if let data = input.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cmd = obj["cmd"] as? String {
            let args = (obj["args"] as? [Any] ?? []).map { v -> String in
                if let s = v as? String { return s }
                if let n = v as? NSNumber { return n.stringValue }
                return "\(v)"
            }
            if cmd == "quit" { print(jsonLine(["ok": true, "ms": 0, "value": "bye"])); break }
            do {
                answer = ["ok": true, "value": try run([cmd] + args)]
            } catch let f as Failure {
                answer = ["ok": false, "code": Int(f.code), "error": f.message]
            } catch {
                answer = ["ok": false, "error": "\(error)"]
            }
        } else {
            answer = ["ok": false, "error": "bad json: expected {\"cmd\":\"...\",\"args\":[...]}"]
        }
        answer["ms"] = Int(Date().timeIntervalSince(start) * 1000)
        print(jsonLine(answer))
    }
    exit(0)
}

do {
    let out = try run(Array(argv.dropFirst(2)))
    if !out.isEmpty { print(out) }
} catch let f as Failure {
    print(f.message)
    exit(f.code)
}
