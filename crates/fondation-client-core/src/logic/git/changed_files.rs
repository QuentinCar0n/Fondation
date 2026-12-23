//! What a changed file is, from its path alone (`ChangedFileKind.swift`).

use std::sync::LazyLock;

use regex::{Regex, RegexBuilder};

use crate::logic::plan::grouped;

/// In the order of the breakdown line.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChangedFileKind {
    Code,
    Tests,
    Mocks,
    Generated,
    Docs,
}

const KINDS: [(ChangedFileKind, &str); 5] = [
    (ChangedFileKind::Code, "Code"),
    (ChangedFileKind::Tests, "Tests"),
    (ChangedFileKind::Mocks, "Mocks"),
    (ChangedFileKind::Generated, "Generated"),
    (ChangedFileKind::Docs, "Docs"),
];

const GENERATED_FILES: [&str; 26] = [
    ".terraform.lock.hcl",
    "bun.lock",
    "bun.lockb",
    "cargo.lock",
    "composer.lock",
    "deno.lock",
    "flake.lock",
    "gemfile.lock",
    "go.sum",
    "go.work.sum",
    "gradle.lockfile",
    "mix.lock",
    "module.bazel.lock",
    "npm-shrinkwrap.json",
    "package-lock.json",
    "package.resolved",
    "packages.lock.json",
    "pdm.lock",
    "pipfile.lock",
    "pixi.lock",
    "pnpm-lock.yaml",
    "podfile.lock",
    "poetry.lock",
    "pubspec.lock",
    "uv.lock",
    "yarn.lock",
];
const GENERATED_DIRS: [&str; 3] = ["__generated__", "_generated", "generated"];
const MOCK_DIRS: [&str; 10] = [
    "__fixtures__",
    "__mocks__",
    "__snapshots__",
    "fakes",
    "fixture",
    "fixtures",
    "mock",
    "mocks",
    "stubs",
    "testdata",
];
const TEST_DIRS: [&str; 9] = [
    "__tests__",
    "__test__",
    "cypress",
    "e2e",
    "evals",
    "spec",
    "specs",
    "test",
    "tests",
];

fn rule(pattern: &str, any_case: bool) -> Regex {
    RegexBuilder::new(pattern)
        .case_insensitive(any_case)
        .build()
        .expect("a pattern of this file")
}

static GENERATED_NAME: LazyLock<Regex> = LazyLock::new(|| {
    rule(
        r"(^zz_generated\.|\.generated\.|\.gen\.|\.(g|freezed)\.dart$|\.designer\.cs$|\.g(\.i)?\.cs$|\.pb\.(gw\.)?go$|\.(pb|grpc)\.swift$|\.pb(grpc|enum|json|server)?\.dart$|_pb2(_grpc)?\.pyi?$|_pb\.(js|ts|d\.ts)$|\.pb\.(cc|h)$|\.min\.(js|css)$|\.([cm]?js|jsx|d\.[cm]?ts|css)\.map$)",
        true,
    )
});
static MOCK_NAME: LazyLock<Regex> = LazyLock::new(|| {
    rule(
        r"(\.snap$|\.(mocks?|fixtures?|stubs?|fakes?)\.[^.]+$)",
        true,
    )
});
static MOCK_PREFIX: LazyLock<Regex> = LazyLock::new(|| {
    rule(
        r"^([Mm]ocks?|[Ff]ixtures?|[Ss]tubs?|[Ff]akes?)([-_.A-Z]|$)",
        false,
    )
});
static TEST_NAME: LazyLock<Regex> = LazyLock::new(|| {
    rule(
        r"(\.(test|spec|e2e|eval|stories)\.[^.]+$|\.(test|spec)-d\.[cm]?[jt]sx?$|\.cy\.[cm]?[jt]sx?$|_(tests?|spec)\.[^.]+$|^test_.+\.py$|^tests\.py$|^conftest\.py$|^(vitest|jest)\.setup\.[^.]+$)",
        true,
    )
});
static CLASS_TEST_NAME: LazyLock<Regex> = LazyLock::new(|| {
    rule(
        r"(Tests?|Spec)\.(java|kt|kts|scala|groovy|cs|php|swift|m)$",
        false,
    )
});
static DOCS_NAME: LazyLock<Regex> =
    LazyLock::new(|| rule(r"\.(md|mdx|markdown|rst|adoc|txt)$", true));
static NOT_DOCS_NAME: LazyLock<Regex> = LazyLock::new(|| {
    rule(
        r"^(requirements.*|(dev|test)-requirements|constraints.*|CMakeLists|robots|llms)\.txt$",
        true,
    )
});
static REQUIREMENTS_PATH: LazyLock<Regex> =
    LazyLock::new(|| rule(r"(^|/)requirements/[^/]+\.txt$", true));

/// Git paths: `/` is the only separator. The first rule that matches wins.
#[uniffi::export]
pub fn changed_file_kind(path: String) -> ChangedFileKind {
    let (dirs, name) = path.rsplit_once('/').unwrap_or(("", &path));
    let dirs = dirs.to_lowercase();
    let within = |set: &[&str]| dirs.split('/').any(|d| set.contains(&d));
    if GENERATED_FILES.contains(&name.to_lowercase().as_str())
        || GENERATED_NAME.is_match(name)
        || within(&GENERATED_DIRS)
    {
        ChangedFileKind::Generated
    } else if MOCK_NAME.is_match(name) || MOCK_PREFIX.is_match(name) || within(&MOCK_DIRS) {
        ChangedFileKind::Mocks
    } else if TEST_NAME.is_match(name) || CLASS_TEST_NAME.is_match(name) || within(&TEST_DIRS) {
        ChangedFileKind::Tests
    } else if DOCS_NAME.is_match(name)
        && !NOT_DOCS_NAME.is_match(name)
        && !REQUIREMENTS_PATH.is_match(&path)
    {
        ChangedFileKind::Docs
    } else {
        ChangedFileKind::Code
    }
}

/// Tests and what supports them: what "Hide test files" hides on a pull request.
#[uniffi::export]
pub fn changed_file_is_test(path: String) -> bool {
    matches!(
        changed_file_kind(path),
        ChangedFileKind::Tests | ChangedFileKind::Mocks
    )
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChangedFileLines {
    pub path: String,
    pub additions: u32,
    pub deletions: u32,
}

/// "Code +12 −3 · Tests +40 −0", without the kinds that have no line; none when nothing changed.
#[uniffi::export]
pub fn changed_files_breakdown(files: Vec<ChangedFileLines>) -> Option<String> {
    let mut sums = [(0i64, 0i64); KINDS.len()];
    for f in files {
        let sum = &mut sums[changed_file_kind(f.path) as usize];
        sum.0 += i64::from(f.additions);
        sum.1 += i64::from(f.deletions);
    }
    let parts: Vec<String> = KINDS
        .iter()
        .zip(sums)
        .filter(|(_, (a, d))| a + d > 0)
        .map(|((_, label), (a, d))| format!("{label} +{} \u{2212}{}", grouped(a), grouped(d)))
        .collect();
    (!parts.is_empty()).then(|| parts.join(" · "))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ChangedFileKind::*;

    #[test]
    fn classifies_changed_files() {
        for (path, kind) in [
            ("Cargo.lock", Generated),
            ("web/dist/app.min.js", Generated),
            ("src/__mocks__/api.ts", Mocks),
            ("src/MockClock.ts", Mocks),
            ("src/Mockup.ts", Code),
            ("src/view.test.tsx", Tests),
            ("Tests/FooTests.swift", Tests),
            ("Sources/Latest.swift", Code),
            ("docs/README.md", Docs),
            ("requirements.txt", Code),
            // Written from the rules.
            ("requirements/dev.txt", Code),
            ("Generated/x.swift", Generated),
            ("api/user.pb.go", Generated),
            ("conftest.py", Tests),
            ("test_a.py", Tests),
            ("generated", Code),
        ] {
            assert_eq!(changed_file_kind(path.into()), kind, "{path}");
        }
        assert!(changed_file_is_test("fixtures/data.json".into()));
    }

    #[test]
    fn breakdown_skips_empty_kinds() {
        let file = |path: &str, additions, deletions| ChangedFileLines {
            path: path.into(),
            additions,
            deletions,
        };
        let line = changed_files_breakdown(vec![
            file("a.swift", 10, 2),
            file("a_test.go", 4, 0),
            file("README.md", 1, 1),
        ]);
        assert_eq!(
            line.as_deref(),
            Some("Code +10 −2 · Tests +4 −0 · Docs +1 −1")
        );
        assert_eq!(changed_files_breakdown(vec![]), None);
        assert_eq!(
            changed_files_breakdown(vec![file("a.rs", 1234, 0)]).as_deref(),
            Some("Code +1,234 −0")
        );
    }
}
