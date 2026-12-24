import Foundation
import Testing
@testable import FondationKit

/// Artifacts and media as the daemon sends them (docs/specs/2026-12-23-artifacts-and-media.md).
struct ArtifactModelsTests {
    private func item(_ kind: String) throws -> TurnItem {
        let json = """
        {"id":"itm_1","thread_id":"thr_1","run_id":"html_render","ordinal":12,
         "created_at_ms":1766500000000,"updated_at_ms":1766500060000,"kind":\(kind)}
        """
        return try JSONDecoder().decode(TurnItem.self, from: Data(json.utf8))
    }

    @Test func anArtifactCarriesItsIdentityAndItsPage() throws {
        let kind = try item("""
        {"type":"html_visual","title":"Focus this week","html":"<p>x</p>","height_px":420,
         "artifact":{"id":"art_1","kind":"chart","state":"ready","version":3,"version_count":3,"design":"fondation"}}
        """).kind
        #expect(kind.html == "<p>x</p>")
        #expect(kind.artifact == ArtifactCardDTO(id: "art_1", kind: "chart", state: "ready", version: 3, versionCount: 3))
        #expect(kind.artifact?.phase == .ready)
        #expect(kind.artifact?.contentKind == .chart)
        #expect(kind.artifact?.hasPage == true)
        #expect(kind.media == nil)
    }

    @Test func aVisualMadeBeforeArtifactsHasNone() throws {
        let kind = try item(#"{"type":"html_visual","title":"T","html":"<p>x</p>","height_px":80}"#).kind
        #expect(kind.artifact == nil)
        #expect(kind.html == "<p>x</p>")
    }

    @Test func everyStateReads() throws {
        func card(_ rest: String) throws -> ArtifactCardDTO {
            try JSONDecoder().decode(ArtifactCardDTO.self, from: Data(#"{"id":"art_1",\#(rest)}"#.utf8))
        }
        let creating = try card(#""kind":"report","state":"creating""#)
        #expect(creating.phase == .creating && !creating.hasPage && creating.design == "fondation")
        let updating = try card(#""kind":"report","state":"updating","version":2,"version_count":2"#)
        #expect(updating.phase == .updating && updating.hasPage)
        let failed = try card(#""kind":"report","state":"failed","version":0,"error":"No data.""#)
        #expect(failed.phase == .failed && !failed.hasPage && failed.error == "No data.")
        // Written by a newer Fondation: an unknown state is ready, an unknown kind is a page.
        let newer = try card(#""kind":"hologram","state":"archived","version":1,"zz":{"a":1}"#)
        #expect(newer.phase == .ready && newer.contentKind == .page)
    }

    @Test func theVersionsAndOneVersionRead() throws {
        let detail = try JSONDecoder().decode(ArtifactDetailDTO.self, from: Data("""
        {"id":"art_1","thread_id":"thr_1","title":"Focus this week","kind":"chart","design":"fondation",
         "state":"ready","error":null,"version":3,"updated_at_ms":1766500060000,"versions":[
          {"version":1,"title":"Focus","bytes":1840,"height_px":420,"created_at_ms":1766500000000},
          {"version":3,"title":"Focus this week","bytes":2210,"height_px":420,"created_at_ms":1766500060000,"note":"Added Sunday"}]}
        """.utf8))
        #expect(detail.versions.map(\.version) == [1, 3])
        #expect(detail.versions.last?.note == "Added Sunday")
        let one = try JSONDecoder().decode(ArtifactVersionDTO.self, from: Data("""
        {"id":"art_1","version":1,"title":"Focus","kind":"chart","height_px":420,
         "created_at_ms":1766500000000,"note":null,"html":"<!doctype html>"}
        """.utf8))
        #expect(one.html == "<!doctype html>" && one.version == 1)
    }

    @Test func aGroupOfImagesReads() throws {
        let kind = try item("""
        {"type":"media","caption":"Two drafts of the home screen","media":[
          {"media_type":"image","hash_blake3":"9f2c","filename":"home.png","mime":"image/png","size_bytes":482113,
           "width":1206,"height":2622,"alt":"The home screen in dark mode","caption":"Draft A"},
          {"media_type":"image","hash_blake3":"9f2d","filename":"b.png","mime":"image/png","size_bytes":10,
           "width":10,"height":10}]}
        """).kind
        #expect(kind.caption == "Two drafts of the home screen")
        let media = try #require(kind.media)
        #expect(media.count == 2)
        #expect(media[0].width == 1206 && media[0].accessibilityText == "The home screen in dark mode")
        #expect(media[1].accessibilityText == "b.png")
        #expect(kind.artifact == nil)
    }

    @Test func aVideoAndASoundRead() throws {
        let video = try #require(try item("""
        {"type":"media","media":[{"media_type":"video","hash_blake3":"77ab","filename":"demo.mp4","mime":"video/mp4",
          "size_bytes":18350080,"width":1080,"height":1920,"duration_ms":42000,
          "poster":{"hash_blake3":"c01d","filename":"poster.jpg","mime":"image/jpeg","size_bytes":88211}}]}
        """).kind.media?.first)
        #expect(video.durationMs == 42000 && video.poster?.filename == "poster.jpg" && video.waveform.isEmpty)
        let audio = try #require(try item("""
        {"type":"media","media":[{"media_type":"audio","hash_blake3":"5e10","filename":"note.m4a","mime":"audio/mp4",
          "size_bytes":912344,"duration_ms":61500,"waveform":[4,18,62,100,71]}]}
        """).kind.media?.first)
        #expect(audio.waveform == [4, 18, 62, 100, 71] && audio.width == nil && audio.poster == nil)
    }

    @Test func anItemWithAnArtifactSurvivesTheLocalCache() throws {
        let first = try item("""
        {"type":"html_visual","title":"T","html":"<p>x</p>","height_px":80,
         "artifact":{"id":"art_1","kind":"table","state":"failed","version":1,"version_count":1,"error":"Stopped.","design":"own"}}
        """)
        let again = try JSONDecoder().decode(TurnItem.self, from: JSONEncoder().encode(first))
        #expect(again == first)
    }
}
