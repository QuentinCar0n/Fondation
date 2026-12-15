import Foundation
import Testing

@testable import ComputerHelperCore

struct AXTreeTests {
    @Test func secureFieldValueIsMasked() {
        let root = AXNode(role: "AXWindow", bundleId: "com.example.app", children: [
            AXNode(role: "AXSecureTextField", value: "hunter2"),
            AXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "s3cret"),
            AXNode(role: "AXTextField", value: "visible"),
        ])
        let nodes = pruneTree(root, maxDepth: 5)
        #expect(nodes.map(\.value) == [nil, "<redacted>", "<redacted>", "visible"])
        let json = String(decoding: try! JSONEncoder().encode(nodes), as: UTF8.self)
        #expect(!json.contains("hunter2") && !json.contains("s3cret"))
    }

    @Test func prunesToDepthAndNodeBudget() {
        // Root with 3 children, each with 3 children, each with 3 children (1 + 3 + 9 + 27).
        func tree(_ depth: Int) -> [AXNode] {
            depth == 0 ? [] : (0..<3).map { _ in AXNode(role: "AXGroup", children: tree(depth - 1)) }
        }
        let root = AXNode(role: "AXApplication", bundleId: "com.example.app", children: tree(3))
        #expect(pruneTree(root, maxDepth: 3).count == 40)
        let depth1 = pruneTree(root, maxDepth: 1)
        #expect(depth1.count == 4)
        #expect(depth1.allSatisfy { $0.depth <= 1 })
        #expect(depth1[1].childCount == 3)
        #expect(pruneTree(root, maxDepth: 0).count == 1)

        // Budget: breadth first, so the upper levels are kept whole.
        let budget = pruneTree(root, maxDepth: 10, maxNodes: 10)
        #expect(budget.count == 10)
        #expect(budget.prefix(4).map(\.depth) == [0, 1, 1, 1])
        #expect(budget.allSatisfy { $0.depth <= 2 })
        #expect(budget[0].parentId == nil)
        #expect(budget[4].parentId == budget[1].id)
        #expect(budget[4].id == "com.example.app|0.0")

        let wide = AXNode(role: "AXList", bundleId: "com.example.app", children: (0..<5000).map { _ in AXNode(role: "AXRow") })
        #expect(pruneTree(wide, maxDepth: 1).count == 2000)
    }

    /// m9: every returned ID must parse, so a root without a bundle ID gives nothing.
    @Test func rootWithoutBundleGivesNoNodes() {
        let root = AXNode(role: "AXWindow", children: [AXNode(role: "AXButton")])
        #expect(pruneTree(root, maxDepth: 3).isEmpty)
        #expect(pruneTree(root, bundleId: "", maxDepth: 3).isEmpty)
        let nodes = pruneTree(root, bundleId: "com.example.app", maxDepth: 3)
        #expect(nodes.count == 2)
        #expect(nodes.allSatisfy { ElementID.parse($0.id) != nil })
    }

    @Test func elementIdRoundTrips() {
        let cases: [(String, [Int], String?)] = [
            ("com.apple.TextEdit", [], nil),
            ("com.apple.TextEdit", [0, 2, 11], nil),
            ("com.apple.TextEdit", [3], ""),
            ("com.apple.Notes", [1, 0], "save|button/ é+="),
        ]
        for (bundle, path, ident) in cases {
            let id = ElementID.make(bundleId: bundle, path: path, identifier: ident)
            let parsed = ElementID.parse(id)
            #expect(parsed?.bundleId == bundle)
            #expect(parsed?.path == path)
            #expect(parsed?.identifier == ident)
        }
        for bad in ["", "|0", "com.a", "com.a|x", "com.a|1..2", "com.a|-1", "com.a|01", "com.a|1|***", "a|1|b|c"] {
            #expect(ElementID.parse(bad) == nil, "\(bad)")
        }
    }

    @Test func neverCaptureDefaults() {
        #expect(NeverCapture.defaults == [
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.bitwarden.desktop",
            "com.apple.keychainaccess",
            "com.apple.Passwords",
        ])
        #expect(NeverCapture.effective(nil) == NeverCapture.defaults)
        #expect(NeverCapture.effective([]) == NeverCapture.defaults)
        #expect(NeverCapture.effective(["x.y"]) == ["x.y"])
    }
}
