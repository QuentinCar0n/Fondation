import ApplicationServices
import CoreGraphics
import Foundation

/// Runs blocking accessibility calls off the cooperative pool. AX messaging is synchronous
/// IPC to the target app (up to `AccessibilityReader.messagingTimeout` per call), so it must
/// not hold a Swift concurrency thread. `AXUIElement` values never leave the closures.
///
/// Two lanes: `run` (one serial queue) for tree reads and actions, which are bounded by
/// `AXBudget`; `quick` (a concurrent queue) for the short lookups of `status` and `inspect`,
/// so a frozen app being read never delays them.
enum AXQueue {
    private static let serial = DispatchQueue(label: "fondation.helper.ax", qos: .userInitiated)
    private static let lookups = DispatchQueue(
        label: "fondation.helper.ax-quick", qos: .userInitiated, attributes: .concurrent)

    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await on(serial, body)
    }

    static func quick<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await on(lookups, body)
    }

    private static func on<T: Sendable>(
        _ queue: DispatchQueue, _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try body() }) }
        }
    }
}

/// Wall-clock budget of one AX operation. Expires at its deadline, or as soon as the target
/// app answers `cannotComplete` (it is busy or frozen: every further call would wait for the
/// full messaging timeout).
final class AXBudget {
    private let deadline: Date
    private(set) var stalled = false

    init(seconds: TimeInterval) {
        deadline = Date().addingTimeInterval(seconds)
    }

    var expired: Bool { stalled || Date() >= deadline }

    func note(_ error: AXError) {
        if error == .cannotComplete { stalled = true }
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
    /// Wall-clock budget of a whole `ax_tree` read: past it, the nodes read so far are
    /// returned with `truncated`.
    static let treeSeconds: TimeInterval = 2
    /// Budget of resolving one element (path walk, then identifier search).
    static let elementSeconds: TimeInterval = 1.5
    /// Role of a node that was not read (past the depth, the node or the time budget). Such
    /// nodes keep the children counts and element paths right; they are never returned.
    static let unreadRole = "FondationUnread"

    /// Sets the messaging timeout of every element (set on the system-wide element, it
    /// applies globally; on an app element it covers that element only). Called once by
    /// `SystemBackend.init`.
    static func setGlobalTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), messagingTimeout)
    }

    /// The role the policy judges: `AXSecureTextField` when it is the subrole (an
    /// `NSSecureTextField` reports role `AXTextField`, subrole `AXSecureTextField`).
    static func effectiveRole(role: String?, subrole: String?) -> String? {
        if subrole == AXTree.secureRole { return subrole }
        return role
    }

    // MARK: Tree

    /// Breadth first from the application element, so the first `maxNodes` read are exactly
    /// the ones `pruneTree` keeps. Nodes at `maxDepth` get unread placeholder children
    /// (counted, not read) so `childCount` stays the app's real count. The whole read has a
    /// `treeSeconds` budget: once it expires (or the app stalls), the remaining nodes stay
    /// unread and `truncated` is true.
    static func readTree(pid: pid_t, bundleId: String, maxDepth: Int, maxNodes: Int) throws
        -> (root: AXNode, truncated: Bool)
    {
        let budget = AXBudget(seconds: treeSeconds)
        let app = application(pid)
        if let error = probe(app) { throw error }
        let unread = AXNode(role: unreadRole)
        var nodes: [AXNode] = []
        var parents: [Int?] = []
        var queue: [(element: AXUIElement?, parent: Int?, depth: Int)] = [(app, nil, 0)]
        var head = 0
        var read = 0
        var truncated = false
        while head < queue.count {
            let (element, parent, depth) = queue[head]
            head += 1
            let index = nodes.count
            parents.append(parent)
            guard let element, depth <= maxDepth, read < maxNodes else {
                nodes.append(unread)
                continue
            }
            if index > 0 && budget.expired {
                truncated = true
                nodes.append(unread)
                continue
            }
            read += 1
            var node = describe(element, budget: budget)
            if index == 0 { node.bundleId = bundleId }
            nodes.append(node)
            // A stall or time-out during this node: no further calls on it.
            if index > 0 && budget.expired {
                truncated = true
                continue
            }
            if depth < maxDepth {
                for child in children(element, budget: budget) {
                    queue.append((child, index, depth + 1))
                }
            } else {
                let count = childCount(element, budget: budget)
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
        return (build(0), truncated || budget.stalled)
    }

    /// Attributes read in one round trip per node.
    private static let describeAttributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        "AXIdentifier", kAXPositionAttribute, kAXSizeAttribute,
    ]

    /// Role, subrole, title, identifier and frame in one `AXUIElementCopyMultipleAttributeValues`
    /// round trip; the value in a second one, only when `mayReadValue` allows it (never for a
    /// password field, nor when the field kind could not be established).
    static func describe(_ element: AXUIElement, budget: AXBudget? = nil) -> AXNode {
        var raw: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element, describeAttributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0),
            &raw)
        budget?.note(err)
        let slots: [AnyObject] = err == .success ? ((raw as? [AnyObject]) ?? []) : []
        func slot(_ i: Int) -> AnyObject? { i < slots.count ? slots[i] : nil }
        func at(_ i: Int) -> AnyObject? { slot(i).flatMap(present) }
        let role = (at(0) as? String) ?? ""
        let subrole = at(1) as? String
        var title = at(2) as? String
        if title?.isEmpty ?? true { title = at(3) as? String }
        if title?.isEmpty ?? true { title = nil }
        let identifier = at(4) as? String
        let frame = frameFrom(position: at(5), size: at(6))
        let readValue =
            mayReadValue(batchError: err, roleSlot: slot(0), subroleSlot: slot(1))
            && !(budget?.expired ?? false)
        return AXNode(
            role: role, subrole: subrole, title: title.map(clip),
            value: readValue ? valueText(element, budget: budget) : nil,
            identifier: identifier, frame: frame)
    }

    /// Fail closed: the value is read only when the batch succeeded, the role is a known
    /// non-empty string, the subrole slot is a string or an attribute the element reports as
    /// absent (`noValue`, `attributeUnsupported`), and neither is `AXSecureTextField`. A
    /// failed or partial read emits no value: an unknown field may be a password field.
    static func mayReadValue(batchError: AXError, roleSlot: AnyObject?, subroleSlot: AnyObject?)
        -> Bool
    {
        guard batchError == .success, let role = roleSlot as? String, !role.isEmpty,
            role != AXTree.secureRole
        else { return false }
        if let subrole = subroleSlot as? String { return subrole != AXTree.secureRole }
        guard let subroleSlot, let code = axErrorCode(subroleSlot) else { return false }
        return code == .noValue || code == .attributeUnsupported
    }

    /// The error code carried by a slot of `AXUIElementCopyMultipleAttributeValues`, nil when
    /// the slot is a real value.
    static func axErrorCode(_ slot: AnyObject) -> AXError? {
        let cf = slot as CFTypeRef
        guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
        let value = cf as! AXValue
        guard AXValueGetType(value) == .axError else { return nil }
        var code = AXError.success
        guard AXValueGetValue(value, .axError, &code) else { return .failure }
        return code
    }

    // MARK: Elements

    /// The element of an `ElementID` in app `pid`: by its child path, checked against its
    /// `AXIdentifier` when the ID carries one, else searched by that identifier.
    static func element(pid: pid_t, path: [Int], identifier: String?) throws -> AXUIElement {
        let budget = AXBudget(seconds: elementSeconds)
        let app = application(pid)
        if let error = probe(app) { throw error }
        var current: AXUIElement? = app
        for i in path {
            guard let el = current, !budget.expired else {
                current = nil
                break
            }
            let kids = children(el, budget: budget)
            current = i < kids.count ? kids[i] : nil
        }
        if let el = current,
            identifier == nil || string(el, "AXIdentifier", budget: budget) == identifier
        {
            return el
        }
        if let identifier, let found = search(identifier, under: app, budget: budget) {
            return found
        }
        throw HelperFailure(
            .notFound, budget.stalled ? "app did not respond" : "element not found")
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
    /// What the policy learns about the keyboard focus.
    enum FocusRead: Sendable, Equatable {
        /// No element has the focus.
        case none
        /// The focused element's role, `AXSecureTextField` for a password field.
        case role(String)
        /// The focus could not be read (error, timeout, unreadable role or subrole).
        case unknown
    }

    /// The focused element, telling "no focus" from a failed read (I4: an unreadable focus
    /// fails closed in the daemon).
    static func focusRead() -> FocusRead {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value)
        guard err == .success else {
            return classifyFocus(
                focusError: err, role: nil, roleError: .success, subrole: nil, subroleError: .success)
        }
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unknown }
        let el = value as! AXUIElement
        var role: CFTypeRef?
        let roleError = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
        var subrole: CFTypeRef?
        let subroleError = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subrole)
        return classifyFocus(
            focusError: .success, role: role as? String, roleError: roleError,
            subrole: subrole as? String, subroleError: subroleError)
    }

    /// `none` only when the system reports no focused element; the role must be read and the
    /// subrole read or reported absent, else `unknown`.
    static func classifyFocus(
        focusError: AXError, role: String?, roleError: AXError, subrole: String?,
        subroleError: AXError
    ) -> FocusRead {
        if focusError == .noValue { return .none }
        guard focusError == .success, roleError == .success, let role, !role.isEmpty else {
            return .unknown
        }
        switch subroleError {
        case .success:
            guard let subrole else { return .unknown }
            return .role(effectiveRole(role: role, subrole: subrole) ?? role)
        case .noValue, .attributeUnsupported:
            return .role(role)
        default:
            return .unknown
        }
    }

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

    private static func attribute(_ el: AXUIElement, _ name: String, budget: AXBudget? = nil)
        -> CFTypeRef?
    {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &value)
        budget?.note(err)
        guard err == .success else { return nil }
        return value
    }

    private static func string(_ el: AXUIElement, _ name: String, budget: AXBudget? = nil)
        -> String?
    {
        attribute(el, name, budget: budget) as? String
    }

    private static func children(_ el: AXUIElement, budget: AXBudget? = nil) -> [AXUIElement] {
        (attribute(el, kAXChildrenAttribute, budget: budget) as? [AXUIElement]) ?? []
    }

    private static func childCount(_ el: AXUIElement, budget: AXBudget? = nil) -> Int {
        var count: CFIndex = 0
        let err = AXUIElementGetAttributeValueCount(el, kAXChildrenAttribute as CFString, &count)
        budget?.note(err)
        guard err == .success else { return 0 }
        return max(0, count)
    }

    private static func valueText(_ el: AXUIElement, budget: AXBudget? = nil) -> String? {
        guard let value = attribute(el, kAXValueAttribute, budget: budget) else { return nil }
        if let s = value as? String { return clip(s) }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    /// One slot of `AXUIElementCopyMultipleAttributeValues`: a missing attribute comes back
    /// as an `AXValue` of type `.axError`.
    private static func present(_ value: AnyObject) -> AnyObject? {
        axErrorCode(value) == nil ? value : nil
    }

    private static func frame(_ el: AXUIElement) -> [Double]? {
        frameFrom(
            position: attribute(el, kAXPositionAttribute), size: attribute(el, kAXSizeAttribute))
    }

    private static func frameFrom(position: CFTypeRef?, size: CFTypeRef?) -> [Double]? {
        guard let p = position, let s = size,
            CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
            AXValueGetValue(s as! AXValue, .cgSize, &extent)
        else { return nil }
        return [point.x, point.y, extent.width, extent.height].map { Double($0) }
    }

    private static func search(_ identifier: String, under root: AXUIElement, budget: AXBudget)
        -> AXUIElement?
    {
        var queue: [AXUIElement] = [root]
        var head = 0
        while head < queue.count, head < searchBudget, !budget.expired {
            let el = queue[head]
            head += 1
            if string(el, "AXIdentifier", budget: budget) == identifier { return el }
            queue.append(contentsOf: children(el, budget: budget))
        }
        return nil
    }

    private static func clip(_ s: String) -> String {
        s.count > maxValueLength ? String(s.prefix(maxValueLength)) : s
    }
}
