import Foundation

/// One accessibility element as read from an app (Task 18 fills it from `AXUIElement`).
/// `bundleId` is required on the root for `pruneTree(_:maxDepth:maxNodes:)`: element IDs of
/// the whole tree use it.
public struct AXNode: Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var value: String?
    public var identifier: String?
    /// `[x, y, w, h]` in screen points.
    public var frame: [Double]?
    public var bundleId: String?
    public var children: [AXNode]

    public init(
        role: String, subrole: String? = nil, title: String? = nil, value: String? = nil,
        identifier: String? = nil, frame: [Double]? = nil, bundleId: String? = nil,
        children: [AXNode] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.identifier = identifier
        self.frame = frame
        self.bundleId = bundleId
        self.children = children
    }

    /// Password fields: role or subrole `AXSecureTextField`.
    public var isSecure: Bool {
        role == AXTree.secureRole || subrole == AXTree.secureRole
    }
}

/// One element of the pruned tree, as returned by `ax_tree`.
public struct PrunedNode: Codable, Sendable, Equatable {
    public var id: String
    public var parentId: String?
    public var depth: Int
    public var role: String
    public var subrole: String?
    public var title: String?
    public var value: String?
    public var frame: [Double]?
    /// Children in the app, including those cut by the depth or node budget.
    public var childCount: Int
}

public enum AXTree {
    public static let secureRole = "AXSecureTextField"
    public static let redacted = "<redacted>"
}

/// Prunes the tree of the app given by `root.bundleId`. A root without a bundle ID gives no
/// nodes: none of them could be addressed by an element ID.
public func pruneTree(_ root: AXNode, maxDepth: Int, maxNodes: Int = 2000) -> [PrunedNode] {
    guard let bundleId = root.bundleId, !bundleId.isEmpty else { return [] }
    return pruneTree(root, bundleId: bundleId, maxDepth: maxDepth, maxNodes: maxNodes)
}

/// Breadth first, so a node budget keeps the upper levels whole. The root is depth 0; nodes
/// deeper than `maxDepth` and nodes past `maxNodes` are left out. Values of password fields
/// are replaced with `<redacted>`. An empty `bundleId` gives no nodes.
public func pruneTree(_ root: AXNode, bundleId: String, maxDepth: Int, maxNodes: Int = 2000)
    -> [PrunedNode]
{
    guard maxNodes > 0, maxDepth >= 0, !bundleId.isEmpty else { return [] }
    var out: [PrunedNode] = []
    var queue: [(node: AXNode, path: [Int], depth: Int, parent: String?)] = [(root, [], 0, nil)]
    var head = 0
    while head < queue.count, out.count < maxNodes {
        let (node, path, depth, parent) = queue[head]
        head += 1
        let id = ElementID.make(bundleId: bundleId, path: path, identifier: node.identifier)
        out.append(
            PrunedNode(
                id: id, parentId: parent, depth: depth, role: node.role, subrole: node.subrole,
                title: node.title, value: node.isSecure ? AXTree.redacted : node.value,
                frame: node.frame, childCount: node.children.count))
        if depth < maxDepth {
            for (i, child) in node.children.enumerated() {
                queue.append((child, path + [i], depth + 1, id))
            }
        }
    }
    return out
}

/// Stable element IDs: `<bundleId>|<child path joined by dots>[|<base64url identifier>]`.
/// The root has an empty path. The identifier (`AXIdentifier`) lets the helper find the
/// element again if the tree moved; it is encoded so any text survives.
public enum ElementID {
    public static func make(bundleId: String, path: [Int], identifier: String?) -> String {
        var id = bundleId + "|" + path.map(String.init).joined(separator: ".")
        if let identifier {
            id += "|" + base64url(identifier)
        }
        return id
    }

    public static func parse(_ id: String) -> (bundleId: String, path: [Int], identifier: String?)? {
        let parts = id.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3, !parts[0].isEmpty else { return nil }
        var path: [Int] = []
        if !parts[1].isEmpty {
            for piece in parts[1].split(separator: ".", omittingEmptySubsequences: false) {
                guard let i = Int(piece), i >= 0, String(i) == piece else { return nil }
                path.append(i)
            }
        }
        var identifier: String?
        if parts.count == 3 {
            guard let decoded = fromBase64url(parts[2]) else { return nil }
            identifier = decoded
        }
        return (parts[0], path, identifier)
    }

    private static func base64url(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func fromBase64url(_ s: String) -> String? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let data = Data(base64Encoded: b) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
