import Foundation

/// [ios-parity2] T3 packages/shared/changedFileKind.ts : range un fichier modifié par son seul chemin
/// (fichiers générés, mocks et fixtures, tests, documentation, code) et somme les lignes par catégorie.
public enum ChangedFileKind: String, CaseIterable, Sendable {
    case code, tests, mocks, generated, docs

    public var label: String {
        switch self {
        case .code: "Code"
        case .tests: "Tests"
        case .mocks: "Mocks"
        case .generated: "Generated"
        case .docs: "Docs"
        }
    }

    private static let generatedFiles: Set<String> = [
        ".terraform.lock.hcl", "bun.lock", "bun.lockb", "cargo.lock", "composer.lock", "deno.lock", "flake.lock",
        "gemfile.lock", "go.sum", "go.work.sum", "gradle.lockfile", "mix.lock", "module.bazel.lock",
        "npm-shrinkwrap.json", "package-lock.json", "package.resolved", "packages.lock.json", "pdm.lock",
        "pipfile.lock", "pixi.lock", "pnpm-lock.yaml", "podfile.lock", "poetry.lock", "pubspec.lock", "uv.lock", "yarn.lock",
    ]
    private static let generatedName = try! NSRegularExpression(pattern: #"(^zz_generated\.|\.generated\.|\.gen\.|\.(g|freezed)\.dart$|\.designer\.cs$|\.g(\.i)?\.cs$|\.pb\.(gw\.)?go$|\.(pb|grpc)\.swift$|\.pb(grpc|enum|json|server)?\.dart$|_pb2(_grpc)?\.pyi?$|_pb\.(js|ts|d\.ts)$|\.pb\.(cc|h)$|\.min\.(js|css)$|\.([cm]?js|jsx|d\.[cm]?ts|css)\.map$)"#, options: .caseInsensitive)
    private static let generatedDirs: Set<String> = ["__generated__", "_generated", "generated"]
    private static let mockName = try! NSRegularExpression(pattern: #"(\.snap$|\.(mocks?|fixtures?|stubs?|fakes?)\.[^.]+$)"#, options: .caseInsensitive)
    private static let mockPrefix = try! NSRegularExpression(pattern: #"^([Mm]ocks?|[Ff]ixtures?|[Ss]tubs?|[Ff]akes?)([-_.A-Z]|$)"#)
    private static let mockDirs: Set<String> = ["__fixtures__", "__mocks__", "__snapshots__", "fakes", "fixture", "fixtures", "mock", "mocks", "stubs", "testdata"]
    private static let testName = try! NSRegularExpression(pattern: #"(\.(test|spec|e2e|eval|stories)\.[^.]+$|\.(test|spec)-d\.[cm]?[jt]sx?$|\.cy\.[cm]?[jt]sx?$|_(tests?|spec)\.[^.]+$|^test_.+\.py$|^tests\.py$|^conftest\.py$|^(vitest|jest)\.setup\.[^.]+$)"#, options: .caseInsensitive)
    private static let classTestName = try! NSRegularExpression(pattern: #"(Tests?|Spec)\.(java|kt|kts|scala|groovy|cs|php|swift|m)$"#)
    private static let testDirs: Set<String> = ["__tests__", "__test__", "cypress", "e2e", "evals", "spec", "specs", "test", "tests"]
    private static let docsName = try! NSRegularExpression(pattern: #"\.(md|mdx|markdown|rst|adoc|txt)$"#, options: .caseInsensitive)
    private static let notDocsName = try! NSRegularExpression(pattern: #"^(requirements.*|(dev|test)-requirements|constraints.*|CMakeLists|robots|llms)\.txt$"#, options: .caseInsensitive)
    private static let requirementsPath = try! NSRegularExpression(pattern: #"(^|/)requirements/[^/]+\.txt$"#, options: .caseInsensitive)

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Chemins Git : `/` est le seul séparateur.
    public static func classify(_ path: String) -> ChangedFileKind {
        var segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let name = segments.popLast() ?? ""
        let dirs = Set(segments.map { $0.lowercased() })
        if generatedFiles.contains(name.lowercased()) || matches(generatedName, name) || !dirs.isDisjoint(with: generatedDirs) { return .generated }
        if matches(mockName, name) || matches(mockPrefix, name) || !dirs.isDisjoint(with: mockDirs) { return .mocks }
        if matches(testName, name) || matches(classTestName, name) || !dirs.isDisjoint(with: testDirs) { return .tests }
        if matches(docsName, name) && !matches(notDocsName, name) && !matches(requirementsPath, path) { return .docs }
        return .code
    }

    /// Tests et leur support (mocks, fixtures) : ce que « Hide test files » masque.
    public static func isTest(_ path: String) -> Bool {
        let k = classify(path)
        return k == .tests || k == .mocks
    }

    /// T3 ChangeBreakdownLine : « Code +12 −3 · Tests +40 −0 », catégories vides omises.
    public static func breakdownLine(_ files: [(path: String, additions: Int, deletions: Int)]) -> String? {
        var sums: [ChangedFileKind: (Int, Int)] = [:]
        for f in files {
            let k = classify(f.path)
            sums[k, default: (0, 0)].0 += f.additions
            sums[k, default: (0, 0)].1 += f.deletions
        }
        let parts = allCases.compactMap { k -> String? in
            guard let (a, d) = sums[k], a + d > 0 else { return nil }
            return "\(k.label) +\(a.formatted()) −\(d.formatted())"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
