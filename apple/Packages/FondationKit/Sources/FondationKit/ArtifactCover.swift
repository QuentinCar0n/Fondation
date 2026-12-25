import SwiftUI
import WebKit

// What a page of the viewer shows until it is painted, in Compare and on the way back from it (#31).
// Two new pages need seconds on a busy device: without this, both places stay empty.

/// A picture that stands in for a page, and the size in points of the page it was taken from.
struct ArtifactStandIn {
    let image: CGImage
    let size: CGSize

    /// Its size over a page of this width. The card draws its page a little wider than the viewer, and the strip a
    /// little narrower. Text and charts keep their height there, so only the width is fitted: the lines are where
    /// the live page has them, and nothing moves up or down when it arrives. Far from its own width it is enlarged.
    func fitted(_ width: CGFloat) -> CGSize {
        guard size.width > 0 else { return .zero }
        return CGSize(width: width, height: isNear(width) ? size.height : size.height * width / size.width)
    }

    /// The page at this width is laid out like the one of the picture.
    private func isNear(_ width: CGFloat) -> Bool { size.width > 0 && (0.85...1.25).contains(width / size.width) }

    /// Whether it may stand in at this width. The window of the Mac opens at its own size: from a narrow column the
    /// picture was enlarged 2.4 times for a moment, then the page jumped to its real size. On the iPhone and the iPad
    /// the viewer grows out of the card, so its picture stays.
    func standsIn(at width: CGFloat) -> Bool {
        #if os(macOS)
        isNear(width)
        #else
        true
        #endif
    }
}

struct ArtifactStandInView: View {
    let picture: ArtifactStandIn
    let width: CGFloat

    var body: some View {
        let size = picture.fitted(width)
        Image(decorative: picture.image, scale: 1).resizable().interpolation(.high)
            .frame(width: size.width, height: size.height)
    }
}

/// A page, under its picture or the loading sign until it says that it is on screen.
struct ArtifactCovered<Page: View>: View {
    let size: CGSize
    let picture: () -> ArtifactStandIn?
    let page: (_ shown: @escaping () -> Void) -> Page
    @State private var covered: Bool

    init(_ covered: Bool, size: CGSize, picture: @escaping () -> ArtifactStandIn?, @ViewBuilder page: @escaping (_ shown: @escaping () -> Void) -> Page) {
        self.size = size
        self.picture = picture
        self.page = page
        _covered = State(initialValue: covered)
    }

    var body: some View {
        page { if covered { withAnimation(FMotion.fade) { covered = false } } }
            .overlay(alignment: .top) {
                if covered { cover.allowsHitTesting(false).transition(.opacity) }
            }
    }

    @ViewBuilder private var cover: some View {
        if let picture = picture() {
            ArtifactStandInView(picture: picture, width: size.width)
                .frame(height: size.height, alignment: .top)
                .clipped()
        } else {
            ProgressView().frame(width: size.width, height: size.height)
        }
    }
}

extension ArtifactPageHost {
    /// The page as it is on screen, without the room of the bars. Nil when it is scrolled or enlarged (the next
    /// page starts at its top), not painted yet, or too slow to answer: a tap does not wait for it.
    func still() async -> ArtifactStandIn? {
        guard isShown, let web = webView else { return nil }
        let part = WKSnapshotConfiguration()
        #if os(iOS)
        let room = web.scrollView.contentInset
        part.rect = CGRect(x: 0, y: room.top, width: web.bounds.width, height: web.bounds.height - room.top - room.bottom)
        #else // measured from the top of the page, which the system puts below the bar of the window
        let room = web.safeAreaInsets
        part.rect = CGRect(x: 0, y: 0, width: web.bounds.width, height: web.bounds.height - room.top - room.bottom)
        #endif
        part.afterScreenUpdates = false
        guard part.rect.width > 0, part.rect.height > 0 else { return nil }
        let image = await withCheckedContinuation { (done: CheckedContinuation<CGImage?, Never>) in
            var answered = false
            func answer(_ image: CGImage?) {
                guard !answered else { return }
                answered = true
                done.resume(returning: image)
            }
            web.evaluateJavaScript("scrollY <= 1 && visualViewport.scale < 1.01", in: nil, in: .defaultClient) { place in
                guard case .success(let atTop) = place, atTop as? Bool == true else { return answer(nil) }
                web.takeSnapshot(with: part) { image, _ in
                    #if os(iOS)
                    answer(image?.cgImage)
                    #else
                    answer(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
                    #endif
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                answer(nil)
            }
        }
        return image.map { ArtifactStandIn(image: $0, size: part.rect.size) }
    }
}
