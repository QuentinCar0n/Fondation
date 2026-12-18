import FondationKit
import SwiftUI

// Settings > General > Project grouping (`MobilePref.projectGrouping`): the chat list grouped by project
// puts the projects of one repository together (ProjectGrouping, FondationKit). The repository of each
// project comes from the daemon (`GET /api/project-repositories`); without it every project stays apart.

/// Repository of each project of the connected daemon, read once per set of projects.
@MainActor @Observable
final class MobileProjectRepositories {
    static let shared = MobileProjectRepositories()
    private(set) var byProject: [String: ProjectRepositoryInfo] = [:]
    @ObservationIgnored private var loadedKey = ""

    func refresh(_ store: FondationStoreViewModel) async {
        guard store.isConnected, let shell = store.shell else { return }
        let key = store.baseURL.absoluteString + "|" + shell.projects.map { "\($0.id)=\($0.rootPath)" }.sorted().joined(separator: ",")
        guard key != loadedKey else { return }
        let list = await store.projectRepositories()
        let map = Dictionary(list.map { ($0.projectId, $0) }, uniquingKeysWith: { a, _ in a })
        if map != byProject { byProject = map }
        loadedKey = key
    }
}

/// Groups of projects for the chat list: the projects that show as one, and the name of a group of
/// several. Built once per list render.
struct MobileProjectGroups {
    /// Project id to the ids of every project of its group (itself included).
    private var members: [String: [String]] = [:]
    /// Name of a group of several projects, by member project id.
    private var names: [String: String] = [:]

    init() {}

    init(projects: [Project], grouping: ProjectGrouping, repositories: [String: ProjectRepositoryInfo]) {
        let groups = grouping.groups(projects.map { ($0.id, $0.rootPath) }, repositories: repositories)
        let roots = Dictionary(projects.map { ($0.id, $0.rootPath) }, uniquingKeysWith: { a, _ in a })
        for g in groups {
            for id in g.projectIds { members[id] = g.projectIds }
            guard g.projectIds.count > 1, let first = g.projectIds.first, let repo = repositories[first],
                  let name = grouping.name(rootPath: roots[first] ?? "", repository: repo) else { continue }
            for id in g.projectIds { names[id] = name }
        }
    }

    /// Projects shown by the project filter `scope` (its whole group).
    func scope(_ scope: String) -> Set<String> { Set(members[scope] ?? [scope]) }

    func name(of projectId: String) -> String? { names[projectId] }

    func sameGroup(_ a: String, _ b: String) -> Bool { a == b || (members[a]?.contains(b) ?? false) }

    /// Sections of one group merged into the first one (the most recent): its project stands for the
    /// group, the rows of all of them in list order.
    func merge(_ sections: [MobileChatsProjectSection]) -> [MobileChatsProjectSection] {
        var out: [MobileChatsProjectSection] = []
        for s in sections {
            if let i = out.firstIndex(where: { sameGroup($0.project.id, s.project.id) }) {
                let merged = out[i]
                let rows = merged.rows + s.rows
                let order = ThreadListOrder.active(rows.map(\.thread)).map(\.id)
                let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                out[i] = MobileChatsProjectSection(project: merged.project, rows: order.compactMap { byId[$0] },
                                                   lastActivityMs: max(merged.lastActivityMs, s.lastActivityMs),
                                                   title: name(of: merged.project.id))
            } else {
                out.append(s)
            }
        }
        return out
    }
}

/// The stored grouping and the repositories, read by the chat list.
struct MobileProjectGroupingReader: DynamicProperty {
    @AppStorage(MobilePref.projectGrouping.key) private var raw = ProjectGrouping.default.rawValue

    var grouping: ProjectGrouping { ProjectGrouping(stored: raw) }

    @MainActor func groups(_ shell: ShellSnapshot?) -> MobileProjectGroups {
        guard let shell, grouping != .separate else { return MobileProjectGroups() }
        return MobileProjectGroups(projects: shell.projects, grouping: grouping,
                                   repositories: MobileProjectRepositories.shared.byProject)
    }
}
