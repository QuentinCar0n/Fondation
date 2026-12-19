import Foundation
import Testing
@testable import FondationKit

@Suite struct WhatsNewPolicyTests {
    private static func edition(_ version: String, _ id: String) -> ReleaseEdition {
        ReleaseEdition(version: version, id: id, items: [
            ReleaseNoteItem(kind: .new, symbol: "sparkles", title: "A", detail: "a"),
            ReleaseNoteItem(kind: .fixed, symbol: "hand.raised", title: "B", detail: "b", platforms: [.mac]),
            ReleaseNoteItem(kind: .improved, symbol: "info.circle", title: "C", detail: "c", platforms: [.ios]),
        ])
    }

    private let notes = ReleaseNotes(editions: [edition("0.2.0", "e2"), edition("0.1.0", "e1")])

    private func decide(_ version: String, _ state: WhatsNewState, flag: WhatsNewFlag = .auto,
                        bench: Bool = false, prior: Bool = false) -> (show: ReleaseEdition?, state: WhatsNewState) {
        WhatsNewPolicy.decide(notes: notes, appVersion: version, state: state, flag: flag,
                              isBenchBuild: bench, hasPriorUsage: prior)
    }

    // MARK: Edition selection

    @Test func editionMatchesVersionOrNearestBelow() {
        #expect(notes.edition(for: "0.2.0")?.id == "e2")
        #expect(notes.edition(for: "0.2.3")?.id == "e2") // a patch keeps its feature release notes
        #expect(notes.edition(for: "0.1.9")?.id == "e1")
        #expect(notes.edition(for: "1.0")?.id == "e2")
        #expect(notes.edition(for: "0.0.9") == nil)
    }

    @Test func semanticVersionComparesNumbers() {
        #expect(SemanticVersion("0.10.0") > SemanticVersion("0.9.9"))
        #expect(SemanticVersion("1.0") == SemanticVersion("1.0.0"))
        #expect(SemanticVersion("1.2.0-beta.1") == SemanticVersion("1.2.0"))
    }

    @Test func sectionsFollowKindOrderAndPlatform() {
        let e = Self.edition("0.1.0", "e1")
        #expect(e.sections(for: .ios).map(\.kind) == [.new, .improved])
        #expect(e.sections(for: .mac).map(\.kind) == [.new, .fixed])
    }

    // MARK: Showing once per edition

    @Test func freshInstallShowsNothingAndMarksTheEditionSeen() {
        let r = decide("0.2.0", WhatsNewState())
        #expect(r.show == nil)
        #expect(r.state == WhatsNewState(seenEditionId: "e2", lastLaunchedVersion: "0.2.0"))
        // Next launch of the same version: still nothing.
        #expect(decide("0.2.0", r.state).show == nil)
    }

    @Test func upgradeShowsOnceThenNotAgain() {
        let before = WhatsNewState(seenEditionId: "e1", lastLaunchedVersion: "0.1.0")
        let r = decide("0.2.0", before)
        #expect(r.show?.id == "e2")
        #expect(r.state.seenEditionId == "e1") // seen only once the user closes it
        let closed = WhatsNewState(seenEditionId: "e2", lastLaunchedVersion: "0.2.0")
        #expect(decide("0.2.0", closed).show == nil)
    }

    @Test func notClosedSheetShowsAgainAtNextLaunch() {
        let r = decide("0.2.0", WhatsNewState(seenEditionId: "e1", lastLaunchedVersion: "0.1.0"))
        #expect(decide("0.2.0", r.state).show?.id == "e2")
    }

    @Test func patchReleaseOfSeenEditionShowsNothing() {
        let r = decide("0.2.1", WhatsNewState(seenEditionId: "e2", lastLaunchedVersion: "0.2.0"))
        #expect(r.show == nil)
        #expect(r.state.lastLaunchedVersion == "0.2.1")
    }

    @Test func userOfABuildBeforeThisFeatureIsAnUpgrade() {
        // Nothing saved, but the app was used (saved connection, finished onboarding).
        #expect(decide("0.2.0", WhatsNewState(), prior: true).show?.id == "e2")
        // The first iOS sheet saved only the seen id.
        #expect(decide("0.2.0", WhatsNewState(seenEditionId: "e1")).show?.id == "e2")
        #expect(decide("0.1.0", WhatsNewState(seenEditionId: "e1")).show == nil)
    }

    // MARK: Flags

    @Test func forcedShowsEveryTimeAndNeverNeverShows() {
        let seen = WhatsNewState(seenEditionId: "e2", lastLaunchedVersion: "0.2.0")
        #expect(decide("0.2.0", seen, flag: .always).show?.id == "e2")
        #expect(decide("0.2.0", WhatsNewState(), flag: .always).show?.id == "e2")
        #expect(decide("0.2.0", WhatsNewState(seenEditionId: "e1", lastLaunchedVersion: "0.1.0"), flag: .never).show == nil)
    }

    @Test func benchBuildNeverShowsByItselfButCanBeForced() {
        let upgrade = WhatsNewState(seenEditionId: "e1", lastLaunchedVersion: "0.1.0")
        #expect(decide("0.2.0", upgrade, bench: true).show == nil)
        #expect(decide("0.2.0", upgrade, flag: .always, bench: true).show?.id == "e2")
    }

    @Test func flagReadsLastArgumentThenEnvironment() {
        #expect(WhatsNewFlag.read(arguments: ["app"], environment: [:]) == .auto)
        #expect(WhatsNewFlag.read(arguments: ["app", "-FONDATION_WHATS_NEW", "1"], environment: [:]) == .always)
        // The iOS command server passes 0 first; a scenario's extra arguments come after.
        #expect(WhatsNewFlag.read(arguments: ["app", "-FONDATION_WHATS_NEW", "0", "-FONDATION_WHATS_NEW", "1"], environment: [:]) == .always)
        #expect(WhatsNewFlag.read(arguments: ["app"], environment: ["FONDATION_WHATS_NEW": "0"]) == .never)
        #expect(WhatsNewFlag.read(arguments: ["app", "-FONDATION_WHATS_NEW", "1"], environment: ["FONDATION_WHATS_NEW": "0"]) == .always)
    }

    // MARK: Store and bundled notes

    @Test func storeSavesStateOnlyWithoutAFlag() throws {
        let suite = "whatsnew.tests.\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        let fresh = WhatsNewStore(defaults: d, notes: notes, appVersion: "0.1.0", flag: .auto, isBenchBuild: false, hasPriorUsage: false)
        #expect(fresh.pending == nil)
        #expect(d.string(forKey: WhatsNewStore.seenKey) == "e1")
        let upgraded = WhatsNewStore(defaults: d, notes: notes, appVersion: "0.2.0", flag: .auto, isBenchBuild: false, hasPriorUsage: false)
        #expect(upgraded.pending?.id == "e2")
        upgraded.markSeen(try #require(upgraded.pending))
        let again = WhatsNewStore(defaults: d, notes: notes, appVersion: "0.2.0", flag: .auto, isBenchBuild: false, hasPriorUsage: false)
        #expect(again.pending == nil)
        // A forced proof launch writes nothing.
        d.removePersistentDomain(forName: suite)
        let forced = WhatsNewStore(defaults: d, notes: notes, appVersion: "0.2.0", flag: .always, isBenchBuild: false, hasPriorUsage: false)
        #expect(forced.pending?.id == "e2")
        #expect(d.string(forKey: WhatsNewStore.lastVersionKey) == nil)
        #expect(forced.current?.id == "e2")
    }

    @Test func bundledNotesDecodeAndCoverTheVersionFile() throws {
        let notes = ReleaseNotes.bundled
        #expect(!notes.editions.isEmpty)
        for e in notes.editions {
            #expect(!e.items.isEmpty)
            #expect(!e.sections(for: .ios).isEmpty)
            #expect(!e.sections(for: .mac).isEmpty)
            for i in e.items { #expect(!i.detail.contains("\u{2014}")) }
        }
        // The newest edition covers the repository's VERSION (scripts/check-release-notes.sh warns too).
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../../VERSION").standardized
        if let version = try? String(contentsOf: root, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) {
            #expect(notes.edition(for: version) != nil)
        }
    }
}
