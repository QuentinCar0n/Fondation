import CoreGraphics
import Testing
@testable import FondationKit

/// The picture of a version whose page arrived after its row (#31, bench scenario ART2).
@MainActor
struct ArtifactPictureShowTests {
    /// The page arrives: the view asks again, and the first request is dropped. Its turn to draw can come
    /// after the second one has shown its picture, and it must not put an empty picture in its place.
    @Test func aRequestThatWasReplacedDoesNotEmptyThePicture() async {
        let pictures = ArtifactPictures()
        let request = ArtifactPictureRequest(artifact: "art_show", version: 1, html: "<p>1</p>", size: CGSize(width: 36, height: 28),
                                             scale: 1, look: ArtifactLook(dark: false, script: "", page: 0xFFFFFF))
        var answers = 0
        let replaced = Task { await pictures.show(request) { _ in answers += 1 } }
        replaced.cancel()
        await replaced.value
        #expect(answers == 0)
    }
}
