import CoreGraphics
import Foundation
import Testing
@testable import FondationKit

/// Artifacts of one message come together (#30), and the line that names one in a message (#31).
struct ArtifactRowsTests {
    private func item(_ id: String, _ type: String, artifact: Bool = false) throws -> TurnItem {
        let a = artifact ? #","artifact":{"id":"art_\#(id)","kind":"chart","state":"ready","version":1,"version_count":1}"# : ""
        return try JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id":"\(id)","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"\(type)"\(a)}}
        """.utf8))
    }

    private func arranged(_ list: [(String, String)]) throws -> String {
        let items = try list.map { try item($0.0, $0.1 == "art" ? "html_visual" : $0.1, artifact: $0.1 == "art") }
        return ArtifactRows.arranged(items) { ["user_message", "assistant_message", "error"].contains($0.kind.type) }.map(\.id).joined()
    }

    @Test func artifactsSeparatedByWorkComeTogether() throws {
        #expect(try arranged([("u", "user_message"), ("1", "dynamic_tool"), ("A", "art"), ("2", "dynamic_tool"), ("B", "art"),
                              ("3", "command_execution"), ("C", "art"), ("4", "checkpoint"), ("z", "assistant_message")]) == "u123ABC4z")
    }

    @Test func aReplyOrAMessageKeepsThemApart() throws {
        #expect(try arranged([("A", "art"), ("x", "assistant_message"), ("1", "dynamic_tool"), ("B", "art")]) == "Ax1B")
        #expect(try arranged([("A", "art"), ("1", "dynamic_tool"), ("u", "user_message"), ("B", "art")]) == "A1uB")
    }

    @Test func oneArtifactStaysWhereItIs() throws {
        #expect(try arranged([("1", "dynamic_tool"), ("A", "art"), ("2", "dynamic_tool"), ("z", "assistant_message")]) == "1A2z")
        // A visual made before artifacts is not one.
        #expect(try arranged([("A", "html_visual"), ("2", "dynamic_tool"), ("B", "html_visual")]) == "A2B")
    }

    @Test func mediaOfSeveralCallsComeTogetherToo() throws {
        #expect(try arranged([("1", "dynamic_tool"), ("M", "media"), ("2", "dynamic_tool"), ("N", "media"), ("z", "assistant_message")]) == "12MNz")
        #expect(try arranged([("A", "art"), ("1", "dynamic_tool"), ("M", "media"), ("2", "dynamic_tool"), ("B", "art")]) == "12AMB")
        #expect(try arranged([("M", "media"), ("x", "assistant_message"), ("1", "dynamic_tool"), ("N", "media")]) == "Mx1N")
        // A media is not an artifact: it never joins their group.
        let items = [try item("A", "html_visual", artifact: true), try item("M", "media")]
        #expect(ArtifactRows.group(in: items, from: 0).map(\.id) == ["A"])
    }

    @Test func aGroupEndsAtTheNextItem() throws {
        let items = [try item("A", "html_visual", artifact: true), try item("B", "html_visual", artifact: true), try item("x", "error")]
        #expect(ArtifactRows.group(in: items, from: 0).map(\.id) == ["A", "B"])
        #expect(ArtifactRows.group(in: items, from: 2).isEmpty)
    }

    @Test func theFirstCardIsLargeAndTheNextOnesSmall() {
        func shape(_ n: Int, stacked: Bool = false) -> [[ArtifactGroupLayout.Size]] {
            ArtifactGroupLayout.rows(n, stacked: stacked).map { $0.map(\.size) }
        }
        #expect(shape(0).isEmpty)
        #expect(shape(1) == [[.large]])
        #expect(shape(2) == [[.large], [.wide]])
        #expect(shape(3) == [[.large], [.half, .half]])
        #expect(shape(4) == [[.large], [.half, .half], [.wide]])
        #expect(shape(3, stacked: true) == [[.large], [.wide], [.wide]])
        #expect(ArtifactGroupLayout.rows(5, stacked: false).flatMap { $0.map(\.index) } == [0, 1, 2, 3, 4])
    }

    // MARK: The line of a message

    @Test func theLineOfTheContractReads() {
        let (ref, rest) = ArtifactReference.extract("Make the bars weekly.\n\n[Artifact art_0193f0c2, version 3, \"Focus this week\"]")
        #expect(ref == ArtifactReference(id: "art_0193f0c2", version: 3, title: "Focus this week"))
        #expect(rest == "Make the bars weekly.")
        let (block, _) = ArtifactReference.extract("x\n\n[Artifact art_1, version 3, \"Focus this week\", block \"Focus per day\" (block-2)]")
        #expect(block?.block == ArtifactReference.Block(label: "Focus per day", id: "block-2"))
    }

    @Test func whatTheAppWritesReadsBack() {
        let ref = ArtifactReference(id: "art_1", version: 2, title: "The \"big\"\nreport", block: .init(label: "A [b] (c)", id: "block-1"))
        let (back, rest) = ArtifactReference.extract(ref.message("  Shorter \n"))
        #expect(rest == "Shorter")
        #expect(back?.title == "The 'big' report")
        #expect(back?.block?.label == "A [b] (c)")
    }

    @Test func onlyTheLastLineCounts() {
        for text in ["[Artifact art_1, version 3, \"T\"] please", "[Artifact art_1, version 3, \"T\"]\nafter", "[Artifact x, version 3, \"T\"]", "hello"] {
            let (ref, rest) = ArtifactReference.extract(text)
            #expect(ref == nil && rest == text, "\(text)")
        }
    }
}

/// Which swipes close the full screen, and which ones stay with the page (#31).
struct ArtifactSwipeTests {
    private func closes(y: CGFloat = 400, dx: CGFloat = 0, dy: CGFloat = 600, top: Bool = true, drags: Bool = false) -> Bool {
        ArtifactSwipe.mayClose(start: CGPoint(x: 180, y: y), velocity: CGVector(dx: dx, dy: dy), bar: 110, pageAtTop: top, pageDrags: drags)
    }

    @Test func aSwipeDownClosesFromTheTopOfThePage() {
        #expect(closes())
        #expect(!closes(top: false))
        #expect(!closes(dy: -600))
        #expect(!closes(dx: 500, dy: 600))
    }

    @Test func aFlickClosesAndADragLetGoDoesNot() {
        #expect(ArtifactSwipe.flickCloses(moved: CGSize(width: 10, height: 200), velocity: CGSize(width: 0, height: 1200)))
        #expect(!ArtifactSwipe.flickCloses(moved: CGSize(width: 10, height: 200), velocity: CGSize(width: 0, height: 40)))
        #expect(!ArtifactSwipe.flickCloses(moved: CGSize(width: 180, height: 90), velocity: CGSize(width: 900, height: 900)))
    }

    @Test func aPageThatUsesTheDragKeepsItAndTheBarStillCloses() {
        #expect(!closes(drags: true))
        #expect(closes(y: 80, drags: true))
        #expect(closes(y: 80, top: false))
    }
}

struct ArtifactPictureTests {
    private func image(_ paint: (CGContext) -> Void) throws -> CGImage {
        let c = try #require(CGContext(data: nil, width: 1200, height: 744, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 1200, height: 744))
        paint(c)
        return try #require(c.makeImage())
    }

    /// A busy device gave a picture taken before the page was painted, and the card kept it.
    @Test func aPictureOfNothingIsKnown() throws {
        #expect(ArtifactStill.isPlain(try image { _ in }))
        let word = try image { c in
            c.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            c.fill(CGRect(x: 60, y: 600, width: 90, height: 24))
        }
        #expect(!ArtifactStill.isPlain(word))
    }

    @Test func aSmallCardIsNeverTallerThanItsPicture() {
        for width in [120.0, 176, 190, 361] {
            let picture = ArtifactCardMetrics.pictureHeight(361) / 361
            #expect(ArtifactCardMetrics.smallPictureHeight(width) <= (picture * width).rounded(.up))
        }
    }

    @Test func theColorOfAPageIsReadOnlyWhenSolid() {
        #expect(ArtifactPageHost.solid("rgb(18, 53, 42)") == 0x12352A)
        #expect(ArtifactPageHost.solid("rgba(0, 0, 0, 0)") == nil)
        #expect(ArtifactPageHost.solid("rgb(300, 0, 0)") == nil)
        #expect(ArtifactPageHost.solid("color(display-p3 1 0 0)") == nil)
    }
}

@MainActor
struct ArtifactOfflineTests {
    /// Port 9 answers nothing: the machine is away.
    private func viewer(versions: Int) throws -> ArtifactViewerModel {
        let item = try JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id":"i","thread_id":"t","run_id":"r","ordinal":1,"created_at_ms":1,"updated_at_ms":1,"kind":{"type":"html_visual",\
        "html":"<p>1</p>","artifact":{"id":"art_i","kind":"chart","state":"ready","version":\(versions),"version_count":\(versions)}}}
        """.utf8))
        return ArtifactViewerModel(item, store: FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!))
    }

    @Test func versionsThatDoNotLoadOfferRetry() async throws {
        let model = try viewer(versions: 3)
        await model.loadVersions()
        #expect(model.versionsMissing)
        await model.loadPage(1)
        #expect(model.missing == [1])
    }

    @Test func oneVersionHasNoListToMiss() async throws {
        let model = try viewer(versions: 1)
        await model.loadVersions()
        #expect(!model.versionsMissing)
    }
}
