import ApplicationServices
import CoreGraphics
import Foundation

/// Runs blocking accessibility calls on one serial queue, off the cooperative pool. AX
/// messaging is synchronous IPC to the target app (up to `messagingTimeout` per call), so it
/// must not hold a Swift concurrency thread. `AXUIElement` values never leave the closure.
enum AXQueue {
    private static let queue = DispatchQueue(label: "fondation.helper.ax", qos: .userInitiated)

    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try body() }) }
        }
    }
}

/// What `inspect` needs about one element.
struct ElementInfo: Sendable, Equatable {
    var role: String?
    var frame: [Double]?
}

/// Reads and acts through `AXUIElement`. Everything here is synchronous: call it inside
/// `AXQueue.run`.
///
/// The value of a password field (role or subrole `AXSecureTextField`) is never read: the
/// node goes out with no value and `pruneTree` writes `<redacted>`.
enum AccessibilityReader {
    static let messagingTimeout: Float = 1.0
    /// Longest value kept in a tree node.
    static let maxValueLength = 2000
    /// Nodes looked at when an element is searched by `AXIdentifier` after the tree moved.
    static let searchBudget = 5000

    /// The role the policy judges: `AXSecureTextField` when it is the subrole (an
    /// `NSSecureTextField` reports role `AXTextField`, subrole `AXSecureTextField`).
    static func effectiveRole(role: String?, subrole: String?) -> String? {
        if subrole == AXTree.secureRole { return subrole }
        return role
    }

    // MARK: Tree

    /// Breadth first from the application element, so the first `maxNodes` read are exactly
    /// the ones `pruneTree` keeps. Nodes at `maxDepth` get placeholder children (counted,
    /// not read) so `childCount` stays the app's real count.
    static func readTree(pid: pid_t, bundleId: String, maxDepth: Int, maxNodes: Int) throws
        -> AXNode
    {
        let app = application(pid)
        var nodes: [AXNode] = []
        var parents: [Int?] = []
        var queue: [(element: AXUIElement?, parent: Int?, depth: Int)] = [(app, nil, 0)]
        var head = 0
        var read = 0
        while head < queue.count {
            let (element, parent, depth) = queue[head]
            head += 1
            let index = nodes.count
            parents.append(parent)
            guard let element, depth <= maxDepth, read < maxNodes else {
                nodes.append(AXNode(role: ""))
                continue
            }
            read += 1
            if index == 0 {
                if let error = probe(element) { throw error }
            }
            var node = describe(element)
            if index == 0 { node.bundleId = bundleId }
            nodes.append(node)
            if depth < maxDepth {
                for child in children(element) { queue.append((child, index, depth + 1)) }
            } else {
                let count = childCount(element)
                for _ in 0..<count { queue.append((nil, index, depth + 1)) }
            }
        }
        var childIndices = Array(repeating: [Int](), count: nodes.count)
        for (i, p) in parents.enumerated() { if let p { childIndices[p].append(i) } }
        func build(_ i: Int) -> AXNode {
            var node = nodes[i]
            node.children = childIndices[i].map(build)
            return node
        }
        return build(0)
    }

    /// Role, subrole, title, value (never for a password field), identifier, frame.
    static func describe(_ element: AXUIElement) -> AXNode {
        let role = string(element, kAXRoleAttribute) ?? ""
        let subrole = string(element, kAXSubroleAttribute)
        var title = string(element, kAXTitleAttribute)
        if title?.isEmpty ?? true { title = string(element, kAXDescriptionAttribute) }
        if title?.isEmpty ?? true { title = nil }
        let secure = role == AXTree.secureRole || subrole == AXTree.secureRole
        return AXNode(
            role: role, subrole: subrole, title: title.map(clip),
            value: secure ? nil : valueText(element),
            identifier: string(element, "AXIdentifier"), frame: frame(element))
    }

    // MARK: Elements

    /// The element of an `ElementID` in app `pid`: by its child path, checked against its
    /// `AXIdentifier` when the ID carries one, else searched by that identifier.
    static func element(pid: pid_t, path: [Int], identifier: String?) throws -> AXUIElement {
        let app = application(pid)
        if let error = probe(app) { throw error }
        var current: AXUIElement? = app
        for i in path {
            guard let el = current else { break }
            let kids = children(el)
            current = i < kids.count ? kids[i] : nil
        }
        if let el = current, identifier == nil || string(el, "AXIdentifier") == identifier {
            return el
        }
        if let identifier, let found = search(identifier, under: app) { return found }
        throw HelperFailure(.notFound, "element not found")
    }

    static func elementInfo(pid: pid_t, path: [Int], identifier: String?) throws -> ElementInfo {
        let el = try element(pid: pid, path: path, identifier: identifier)
        return ElementInfo(
            role: effectiveRole(
                role: string(el, kAXRoleAttribute), subrole: string(el, kAXSubroleAttribute)),
            frame: frame(el))
    }

    static func press(pid: pid_t, path: [Int], identifier: String?) throws {
        let el = try element(pid: pid, path: path, identifier: identifier)
        try check(AXUIElementPerformAction(el, kAXPressAction as CFString))
    }

    static func setValue(pid: pid_t, path: [Int], identifier: String?, value: String) throws {
        let el = try element(pid: pid, path: path, identifier: identifier)
        try check(AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFString))
    }

    /// Role of the focused element of the whole system (where typed keys go).
    static func focusedRole() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        guard let value = attribute(system, kAXFocusedUIElementAttribute),
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let el = value as! AXUIElement
        return effectiveRole(
            role: string(el, kAXRoleAttribute), subrole: string(el, kAXSubroleAttribute))
    }

    /// Process of the app that has the keyboard focus, from the system-wide element. Fresh
    /// on every call, unlike `NSWorkspace.frontmostApplication`.
    static func focusedApplicationPid() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        guard let value = attribute(system, kAXFocusedApplicationAttribute),
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else {
            return nil
        }
        return pid
    }

    /// Makes `pid` frontmost and raises one of its windows: the one at `frame` (from the
    /// window list), else the one titled `title` (exact, then contained, case ignored), else
    /// its first window when neither is given.
    static func focusWindow(pid: pid_t, frame: CGRect?, title: String?) throws {
        let app = application(pid)
        if let error = probe(app) { throw error }
        let windows = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var target: AXUIElement?
        if let frame {
            target = windows.first { w in
                guard let f = self.frame(w), f.count == 4 else { return false }
                return abs(f[0] - frame.minX) <= 2 && abs(f[1] - frame.minY) <= 2
                    && abs(f[2] - frame.width) <= 2 && abs(f[3] - frame.height) <= 2
            }
        }
        if target == nil, let title, !title.isEmpty {
            let titled = windows.map { ($0, string($0, kAXTitleAttribute) ?? "") }
            target =
                titled.first { $0.1.caseInsensitiveCompare(title) == .orderedSame }?.0
                ?? titled.first { $0.1.localizedCaseInsensitiveContains(title) }?.0
        }
        if target == nil, frame == nil, title?.isEmpty ?? true { target = windows.first }
        guard let window = target else { throw HelperFailure(.notFound, "window not found") }
        try check(
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue))
        try check(AXUIElementPerformAction(window, kAXRaiseAction as CFString))
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    // MARK: Attribute helpers

    private static func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        return app
    }

    /// `permission_missing` when AX is off for the helper, `not_found` when the app does not
    /// answer at all.
    private static func probe(_ app: AXUIElement) -> HelperFailure? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &value)
        switch err {
        case .success: return nil
        case .apiDisabled: return Permissions.failure(.accessibility)
        default: return HelperFailure(.notFound, "app not found")
        }
    }

    private static func check(_ err: AXError) throws {
        switch err {
        case .success:
            return
        case .apiDisabled:
            throw Permissions.failure(.accessibility)
        case .actionUnsupported, .attributeUnsupported, .illegalArgument:
            throw HelperFailure(.invalidArgs, "element does not support this action")
        case .cannotComplete:
            throw HelperFailure(.notFound, "app did not respond")
        default:
            throw HelperFailure(.notFound, "element not found")
        }
    }

    private static func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private static func string(_ el: AXUIElement, _ name: String) -> String? {
        attribute(el, name) as? String
    }

    private static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attribute(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func childCount(_ el: AXUIElement) -> Int {
        var count: CFIndex = 0
        guard
            AXUIElementGetAttributeValueCount(el, kAXChildrenAttribute as CFString, &count)
                == .success
        else { return 0 }
        return max(0, count)
    }

    private static func valueText(_ el: AXUIElement) -> String? {
        guard let value = attribute(el, kAXValueAttribute) else { return nil }
        if let s = value as? String { return clip(s) }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func frame(_ el: AXUIElement) -> [Double]? {
        guard let p = attribute(el, kAXPositionAttribute), let s = attribute(el, kAXSizeAttribute),
            CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
            AXValueGetValue(s as! AXValue, .cgSize, &size)
        else { return nil }
        return [point.x, point.y, size.width, size.height].map { Double($0) }
    }

    private static func search(_ identifier: String, under root: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var head = 0
        while head < queue.count, head < searchBudget {
            let el = queue[head]
            head += 1
            if string(el, "AXIdentifier") == identifier { return el }
            queue.append(contentsOf: children(el))
        }
        return nil
    }

    private static func clip(_ s: String) -> String {
        s.count > maxValueLength ? String(s.prefix(maxValueLength)) : s
    }
}
