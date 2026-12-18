import Foundation

/// Arrangement of a thread row in the chat list (Settings > Thread rows, T3 ThreadRowLayoutLanes):
/// items on three lines (top, middle, bottom) or hidden. Stored on the device as JSON.
///
/// Item ids: "projectIcon", "title", "time" (time, or the thread's status in its place),
/// "environment", "pullRequest", "provider", "projectName", "branch", "subagents", "issues", and
/// "spacer-N" (pushes the items after it to the end of the line).
public struct ThreadRowLayout: Codable, Equatable, Sendable {
    public var top: [String]
    public var middle: [String]
    public var bottom: [String]
    public var hidden: [String]

    public init(top: [String], middle: [String], bottom: [String], hidden: [String]) {
        self.top = top
        self.middle = middle
        self.bottom = bottom
        self.hidden = hidden
    }

    public static let lanes = ["top", "middle", "bottom", "hidden"]

    /// The default row: icon, title and time on top; environment, issues, pull request and provider
    /// under it. The environment only shows when the device knows several machines.
    public static let standard = ThreadRowLayout(
        top: ["projectIcon", "title", "time"], middle: [],
        bottom: ["environment", "spacer-1", "issues", "pullRequest", "provider"],
        hidden: ["projectName", "branch", "subagents"])

    public static func isSpacer(_ id: String) -> Bool { id.hasPrefix("spacer") }

    /// The stored layout, or the standard one. Items the stored value misses (added by a later version)
    /// go where the standard layout puts them; unknown ids are dropped.
    public static func decode(_ raw: String) -> ThreadRowLayout {
        guard let l = try? JSONDecoder().decode(ThreadRowLayout.self, from: Data(raw.utf8)) else { return .standard }
        return l.completed()
    }

    public var encoded: String {
        String(data: (try? JSONEncoder().encode(self)) ?? Data(), encoding: .utf8) ?? ""
    }

    /// Every item id, in the standard order.
    public static let items: [String] = (standard.top + standard.bottom + standard.hidden).filter { !isSpacer($0) }

    func completed() -> ThreadRowLayout {
        var l = self
        for lane in Self.lanes {
            var seen = Set<String>()
            l[lane] = l[lane].filter { (Self.isSpacer($0) ? lane != "hidden" : Self.items.contains($0)) && seen.insert($0).inserted }
        }
        for id in Self.items where l.lane(of: id) == nil {
            let lane = Self.lanes.first { Self.standard[$0].contains(id) } ?? "hidden"
            l[lane].append(id)
        }
        // The title stays on the top line.
        if let lane = l.lane(of: "title"), lane != "top" {
            l[lane].removeAll { $0 == "title" }
            l.top.insert("title", at: min(1, l.top.count))
        }
        return l
    }

    public subscript(lane: String) -> [String] {
        get { lane == "top" ? top : lane == "middle" ? middle : lane == "bottom" ? bottom : hidden }
        set {
            switch lane {
            case "top": top = newValue
            case "middle": middle = newValue
            case "bottom": bottom = newValue
            default: hidden = newValue
            }
        }
    }

    public func lane(of id: String) -> String? { Self.lanes.first { self[$0].contains(id) } }

    public func shows(_ id: String) -> Bool { lane(of: id).map { $0 != "hidden" } ?? false }

    /// Moves `id` to `lane` at `index` (the end by default). A spacer dropped on Hidden is removed;
    /// the title stays on the top line (it can move along it).
    public mutating func move(_ id: String, to lane: String, at index: Int? = nil) {
        guard let from = self.lane(of: id), !(id == "title" && lane != "top") else { return }
        self[from].removeAll { $0 == id }
        if lane == "hidden" && Self.isSpacer(id) { return }
        var l = self[lane]
        l.insert(id, at: min(max(0, index ?? l.count), l.count))
        self[lane] = l
    }

    /// Moves `id` earlier (-1) or later (+1) on its line.
    public mutating func shift(_ id: String, by d: Int) {
        guard let lane = lane(of: id) else { return }
        var l = self[lane]
        guard let i = l.firstIndex(of: id), l.indices.contains(i + d) else { return }
        l.swapAt(i, i + d)
        self[lane] = l
    }

    /// Shows `id` back on its standard line, or hides it.
    public mutating func setShown(_ id: String, _ on: Bool) {
        if on {
            guard hidden.contains(id) else { return }
            let lane = ["top", "middle", "bottom"].first { Self.standard[$0].contains(id) } ?? "bottom"
            move(id, to: lane)
        } else {
            move(id, to: "hidden")
        }
    }

    public mutating func addSpacer() {
        let n = ([top, middle, bottom].flatMap { $0 }.compactMap { Int($0.replacingOccurrences(of: "spacer-", with: "")) }.max() ?? 0) + 1
        bottom.append("spacer-\(n)")
    }

    /// The lines one row draws. `present` says whether the thread has something to show for an item
    /// (a pull request, a branch, running subagents); spacers are kept between present items.
    /// The top line always draws. A middle or bottom line draws when one of its items is present;
    /// with `sameHeight`, every line that holds an item draws, empty or not, so all rows are as tall.
    /// `needsLine` (an error to show) draws the first line under the top one even when it is empty.
    public func lines(present: (String) -> Bool, sameHeight: Bool, needsLine: Bool = false) -> ThreadRowLines {
        func keep(_ ids: [String]) -> [String] { ids.filter { Self.isSpacer($0) || present($0) } }
        var below: [[String]] = []
        for lane in [middle, bottom] {
            let items = keep(lane)
            let filled = items.contains { !Self.isSpacer($0) }
            let holds = lane.contains { !Self.isSpacer($0) }
            if filled || (sameHeight && holds) { below.append(items) }
        }
        if needsLine && below.isEmpty { below.append(keep(bottom)) }
        return ThreadRowLines(top: keep(top), below: below)
    }
}

/// What one thread row draws: the top line and the lines under it, item ids in order.
public struct ThreadRowLines: Equatable, Sendable {
    public var top: [String]
    public var below: [[String]]

    public init(top: [String], below: [[String]]) {
        self.top = top
        self.below = below
    }
}
