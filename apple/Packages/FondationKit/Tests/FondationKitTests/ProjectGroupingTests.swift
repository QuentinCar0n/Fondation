import Foundation
import Testing
@testable import FondationKit

/// Settings > General > Project grouping (ProjectGrouping.swift).
struct ProjectGroupingTests {
    @Test func remotesOfOneRepositoryNormalizeTheSame() {
        let forms = ["git@github.com:Owner/Repo.git", "https://github.com/owner/repo", "ssh://git@github.com/owner/repo.git",
                     "https://github.com/owner/repo.git/"]
        #expect(Set(forms.map(ProjectGrouping.normalizedRemote)) == ["github.com/owner/repo"])
        #expect(ProjectGrouping.normalizedRemote("ssh://git@host:2222/o/r.git") == "host/o/r")
    }

    static let repos: [String: ProjectRepositoryInfo] = [
        // A monorepo opened twice (two folders) and a second clone of it elsewhere.
        "web": .init(projectId: "web", repoRoot: "/code/mono", remoteUrl: "git@github.com:o/mono.git"),
        "api": .init(projectId: "api", repoRoot: "/code/mono", remoteUrl: "git@github.com:o/mono.git"),
        "web2": .init(projectId: "web2", repoRoot: "/tmp/mono-copy", remoteUrl: "https://github.com/o/mono"),
        // A repository without a remote, and a folder outside git.
        "local": .init(projectId: "local", repoRoot: "/code/local", remoteUrl: nil),
        "notes": .init(projectId: "notes", repoRoot: nil, remoteUrl: nil),
    ]
    static let projects: [(id: String, rootPath: String)] = [
        ("web", "/code/mono/apps/web"), ("api", "/code/mono/apps/api"), ("web2", "/tmp/mono-copy/apps/web"),
        ("local", "/code/local"), ("notes", "/notes"), ("unknown", "/elsewhere"),
    ]

    @Test func byRepositoryMergesEveryFolderAndCloneOfARepository() {
        let g = ProjectGrouping.repository.groups(Self.projects, repositories: Self.repos)
        #expect(g.map(\.projectIds) == [["web", "api", "web2"], ["local"], ["notes"], ["unknown"]])
    }

    @Test func byRepositoryPathKeepsMonorepoFoldersApart() {
        let g = ProjectGrouping.repositoryPath.groups(Self.projects, repositories: Self.repos)
        #expect(g.map(\.projectIds) == [["web", "web2"], ["api"], ["local"], ["notes"], ["unknown"]])
        #expect(ProjectGrouping.repositoryPath.name(rootPath: "/code/mono/apps/web", repository: Self.repos["web"]!) == "mono/apps/web")
        #expect(ProjectGrouping.repository.name(rootPath: "/code/mono/apps/web", repository: Self.repos["web"]!) == "mono")
    }

    @Test func separateKeepsEveryProject() {
        let g = ProjectGrouping.separate.groups(Self.projects, repositories: Self.repos)
        #expect(g.count == Self.projects.count)
    }

    @Test func storedValueDefaultsToRepository() {
        #expect(ProjectGrouping(stored: nil) == .repository)
        #expect(ProjectGrouping(stored: "repository_path") == .repositoryPath)
        #expect(ProjectGrouping(stored: "bogus") == .repository)
    }

    @Test func decodesTheDaemonPayload() throws {
        let json = #"[{"project_id":"p","repo_root":"/r","remote_url":null}]"#
        let v = try JSONDecoder().decode([ProjectRepositoryInfo].self, from: Data(json.utf8))
        #expect(v == [.init(projectId: "p", repoRoot: "/r", remoteUrl: nil)])
    }
}
