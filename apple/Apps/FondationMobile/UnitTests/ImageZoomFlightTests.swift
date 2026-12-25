import SwiftUI
import XCTest
@testable import FondationKit
@testable import FondationMobile

/// One picture goes from its thumbnail to full screen and back (#25, ImageZoomFlight.swift).
@MainActor
final class ImageZoomFlightTests: XCTestCase {
    private var window: UIWindow!
    private let page = UIViewController(), flight = ImageZoomFlight()
    private var hidden: [String: Bool] = [:], closed = 0

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
    }

    override func tearDown() async throws {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window = nil
    }

    private func image(_ size: CGSize) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { UIColor.red.setFill(); $0.fill(CGRect(origin: .zero, size: size)) }
    }

    @discardableResult private func thumbnail(_ id: String, _ frame: CGRect) -> ImageZoomMark {
        let mark = ImageZoomMark(frame: frame)
        mark.radius = 12
        mark.hide = { [weak self] in self?.hidden[id] = $0 }
        window.rootViewController!.view.addSubview(mark)
        mark.place = .init(space: "test", id: id)
        return mark
    }

    /// The page as SwiftUI shows it: over the app, without an animation.
    private func show(_ id: String, picture: UIImage? = nil) {
        page.modalPresentationStyle = .overFullScreen
        page.view.frame = window.bounds
        if let picture {
            let mark = ImageZoomPicture(picture)
            mark.frame = page.view.bounds
            page.view.addSubview(mark)
        }
        flight.place = .init(space: "test", id: id)
        flight.reduced = { false }
        flight.onClosed = { [weak self] in self?.closed += 1 }
        flight.attach(page)
        window.rootViewController!.present(page, animated: false)
    }

    private func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what)
    }

    private let small = CGRect(x: 40, y: 300, width: 60, height: 60)
    private var whole: CGRect { ImageZoom.fitted(2, in: window.bounds) }

    private func same(_ a: CGRect?, _ b: CGRect, _ what: String, line: UInt = #line) {
        guard let a else { return XCTFail("\(what): no picture", line: line) }
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)] { XCTAssertEqual(x, y, accuracy: 0.6, what, line: line) }
    }

    /// The largest rect of a ratio in the middle.
    func testTheWholePictureFitsThePage() {
        let box = CGRect(x: 0, y: 0, width: 400, height: 800)
        XCTAssertEqual(ImageZoom.fitted(2, in: box), CGRect(x: 0, y: 300, width: 400, height: 200))
        XCTAssertEqual(ImageZoom.fitted(0.25, in: box), CGRect(x: 100, y: 0, width: 200, height: 800))
    }

    func testOnePictureLeavesTheThumbnailAndComesBackIntoIt() async throws {
        thumbnail("a", small)
        show("a", picture: image(CGSize(width: 200, height: 100)))
        XCTAssertEqual(page.view.alpha, 0, "the page does not show before the flight")
        try await until("the picture is lifted") { flight.stage != nil }
        same(flight.stage?.rect, small, "it starts on the thumbnail")
        XCTAssertEqual(hidden["a"], true)
        XCTAssertTrue(flight.flying, "the page hides its own picture")

        try await until("the page is open") { flight.phase == .open && flight.stage == nil }
        XCTAssertFalse(flight.flying)
        XCTAssertEqual(page.view.alpha, 1)
        XCTAssertEqual(hidden["a"], true, "the thumbnail stays hidden behind the page")

        flight.close()
        same(flight.stage?.rect, whole, "it starts on the picture of the page")
        XCTAssertTrue(flight.flying)
        try await until("the thumbnail is back") { hidden["a"] == false }
        same(flight.stage?.rect, small, "under the picture that landed on it")
        XCTAssertEqual(page.view.alpha, 0)
        XCTAssertEqual(closed, 0, "the picture leaves after the thumbnail is drawn")
        try await until("the page is gone") { closed == 1 }
    }

    /// A tap during the opening: it goes back from where it is.
    func testAnOpeningTurnsBack() async throws {
        thumbnail("a", small)
        show("a", picture: image(CGSize(width: 200, height: 100)))
        try await until("the picture moves") { flight.phase == .opening && page.view.alpha == 1 }
        flight.close()
        XCTAssertEqual(flight.phase, .closing)
        XCTAssertLessThan(flight.stage?.rect.width ?? .infinity, whole.width)
        try await until("the page is gone") { closed == 1 }
        XCTAssertEqual(hidden["a"], false)
    }

    /// After a page change it goes to the thumbnail of the picture on screen.
    func testAnotherPageClosesIntoItsOwnThumbnail() async throws {
        thumbnail("a", small)
        let other = CGRect(x: 200, y: 500, width: 80, height: 40)
        thumbnail("b", other)
        show("a", picture: image(CGSize(width: 200, height: 100)))
        try await until("the page is open") { flight.phase == .open && flight.stage == nil }
        flight.place = .init(space: "test", id: "b")
        flight.close()
        XCTAssertEqual(hidden, ["a": false, "b": true])
        try await until("the thumbnail is back") { hidden["b"] == false }
        same(flight.stage?.rect, other, "its own thumbnail")
    }

    func testAPullMovesThePictureAndLetsGoIntoTheThumbnail() async throws {
        thumbnail("a", small)
        show("a", picture: image(CGSize(width: 200, height: 100)))
        try await until("the page is open") { flight.phase == .open && flight.stage == nil }
        let finger = CGPoint(x: whole.midX, y: whole.midY)
        flight.drag(from: finger)
        same(flight.stage?.rect, whole, "nothing jumps under the finger")
        flight.drag(to: CGPoint(x: finger.x + 30, y: finger.y + 60), scale: 0.9, gone: 0.2)
        XCTAssertEqual(try XCTUnwrap(flight.stage?.rect.midX), finger.x + 30, accuracy: 0.6)
        XCTAssertEqual(try XCTUnwrap(flight.stage?.rect.midY), finger.y + 60, accuracy: 0.6)
        XCTAssertLessThan(page.view.alpha, 1)
        flight.release(closes: false) // not far enough: back to the page
        try await until("the page is open again") { flight.phase == .open && flight.stage == nil }
        XCTAssertEqual(page.view.alpha, 1)

        flight.drag(from: finger)
        flight.drag(to: CGPoint(x: finger.x, y: finger.y + 200), scale: 0.8, gone: 0.6)
        flight.release(closes: true)
        XCTAssertEqual(flight.phase, .closing)
        try await until("the page is gone") { closed == 1 }
        XCTAssertEqual(hidden["a"], false)
    }

    /// VoiceOver, a keyboard and a finger stay on the page, also while it is invisible or its picture flies.
    func testTheAppUnderThePageIsOutOfReach() async throws {
        thumbnail("a", small)
        let app = try XCTUnwrap(window.rootViewController?.view), field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        app.addSubview(field)
        window.makeKeyAndVisible()
        field.becomeFirstResponder()
        show("a", picture: image(CGSize(width: 200, height: 100)))
        try await until("the picture is lifted") { flight.stage != nil }
        XCTAssertTrue(app.accessibilityElementsHidden)
        XCTAssertFalse(app.isUserInteractionEnabled)
        XCTAssertFalse(field.isFirstResponder)
        try await until("the page is open") { flight.phase == .open && flight.stage == nil }
        flight.close()
        XCTAssertTrue(app.accessibilityElementsHidden)
        try await until("the thumbnail is back") { hidden["a"] == false }
        XCTAssertTrue(app.accessibilityElementsHidden)
        try await until("the page is gone") { closed == 1 }
        XCTAssertFalse(app.accessibilityElementsHidden)
        XCTAssertTrue(app.isUserInteractionEnabled)
    }

    /// A rotation or a new text size moves the two ends during the flight.
    func testAnEndThatMovesDuringTheFlightIsFollowed() async throws {
        let mark = thumbnail("a", small)
        show("a", picture: image(CGSize(width: 200, height: 100)))
        try await until("the picture moves") { flight.phase == .opening && page.view.alpha == 1 }
        let picture = try XCTUnwrap(page.view.subviews.compactMap { $0 as? ImageZoomPicture }.first)
        picture.frame = CGRect(x: 0, y: 60, width: window.bounds.width, height: window.bounds.height - 60)
        try await until("the page is open") { flight.phase == .open }
        same(flight.stage?.rect, ImageZoom.fitted(2, in: picture.frame), "it landed on the picture of the page")
        try await until("the picture is the page's own") { flight.stage == nil }

        flight.close()
        try await until("the picture moves back") { page.view.alpha == 0 }
        mark.frame = CGRect(x: 100, y: 420, width: 90, height: 90)
        try await until("the thumbnail is back") { hidden["a"] == false }
        same(flight.stage?.rect, mark.frame, "it landed on the thumbnail")
        try await until("the page is gone") { closed == 1 }
    }

    /// The thumbnail scrolled away, or it is not there: a fade, and no picture in the air.
    func testWithoutAThumbnailThePageFades() async throws {
        let mark = thumbnail("a", small)
        show("a", picture: image(CGSize(width: 200, height: 100)))
        try await until("the page is open") { flight.phase == .open && flight.stage == nil }
        mark.frame.origin.y = -200
        flight.close()
        XCTAssertNil(flight.stage)
        XCTAssertEqual(hidden["a"], false)
        try await until("the page is gone") { closed == 1 }
    }

    func testReduceMotionFadesOnly() async throws {
        thumbnail("a", small)
        show("a", picture: image(CGSize(width: 200, height: 100)))
        flight.reduced = { true }
        try await until("the page is open") { flight.phase == .open }
        XCTAssertNil(flight.stage)
        XCTAssertNil(hidden["a"])
        flight.close()
        XCTAssertNil(flight.stage)
        try await until("the page is gone") { closed == 1 }
    }

    /// A thumbnail half under the edge of its row lands there, and not over the edge.
    func testARowThatCutsItsThumbnailCutsThePictureToo() throws {
        let row = UIScrollView(frame: CGRect(x: 0, y: 100, width: 200, height: 80)), mark = ImageZoomMark(frame: CGRect(x: 170, y: 10, width: 60, height: 60))
        window.rootViewController!.view.addSubview(row)
        row.addSubview(mark)
        let landing = try XCTUnwrap(mark.landing)
        XCTAssertEqual(landing.rect, CGRect(x: 170, y: 110, width: 60, height: 60))
        XCTAssertEqual(landing.clip, CGRect(x: 0, y: 100, width: 200, height: 80))
        mark.frame.origin.x = 300
        XCTAssertNil(mark.landing)
    }

    /// The real page of SwiftUI: the app stays under it, so its thumbnail is there for the way back.
    func testTheAppStaysUnderThePage() async throws {
        let state = CoverState(picture: image(CGSize(width: 200, height: 100)))
        window.rootViewController = UIHostingController(rootView: CoverScreen(state: state))
        try await Task.sleep(for: .milliseconds(200))
        withImageZoom { state.open = true }
        try await until("the thumbnail hides") { ImageZoom.thumbnail(.init(space: "cover", id: "a"))?.window != nil && state.pictureIsFlying == true }
        try await until("the page is open") { state.pictureIsFlying == false }
        XCTAssertNotNil(ImageZoom.thumbnail(.init(space: "cover", id: "a"))?.landing)
        state.close()
        try await until("the page is gone") { !state.open }
        try await until("nothing is presented") { window.rootViewController?.presentedViewController == nil }
    }

    /// The composer's page: its picture is whole on the first layout and after a rotation, and the flight finds it there.
    func testThePictureOfTheComposerHasTheSizeOfThePage() throws {
        let host = UIHostingController(rootView: MobileZoomableImage(image: image(CGSize(width: 1600, height: 800))).ignoresSafeArea())
        window.rootViewController = host
        for size in [window.bounds.size, CGSize(width: window.bounds.height, height: window.bounds.width)] {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.layoutIfNeeded()
            let mark = try XCTUnwrap(ImageZoom.picture(in: host.view), "\(size)")
            same(mark.rect, ImageZoom.fitted(2, in: host.view.frame), "\(size)")
            same(mark.superview?.frame, CGRect(origin: .zero, size: size), "the image view, \(size)")
        }
    }

    /// Down from anywhere and right from the left edge take the picture away. Sideways the pages turn.
    func testWhichFingerTakesThePictureAway() {
        let middle = CGPoint(x: 200, y: 400), edge = CGPoint(x: 6, y: 400)
        XCTAssertEqual(ImageZoomFlight.Pull(start: middle, velocity: CGPoint(x: 30, y: 300)), .down)
        XCTAssertEqual(ImageZoomFlight.Pull(start: edge, velocity: CGPoint(x: 300, y: 30)), .back)
        XCTAssertNil(ImageZoomFlight.Pull(start: middle, velocity: CGPoint(x: 300, y: 30)))
        XCTAssertNil(ImageZoomFlight.Pull(start: edge, velocity: CGPoint(x: -300, y: 30)))
        XCTAssertNil(ImageZoomFlight.Pull(start: middle, velocity: CGPoint(x: 10, y: -300)))
    }

    /// A second copy of a thumbnail that comes and goes does not take the way back with it.
    func testACopyOfAThumbnailThatGoesLeavesTheOther() {
        let first = thumbnail("a", small), copy = thumbnail("a", small.offsetBy(dx: 80, dy: 0))
        XCTAssertTrue(ImageZoom.thumbnail(.init(space: "test", id: "a")) === copy)
        copy.removeFromSuperview()
        XCTAssertTrue(ImageZoom.thumbnail(.init(space: "test", id: "a")) === first)
    }
}

@MainActor @Observable
private final class CoverState {
    var open = false
    var close: () -> Void = {}
    @ObservationIgnored var pictureIsFlying: Bool?
    let picture: UIImage
    init(picture: UIImage) { self.picture = picture }
}

private struct CoverScreen: View {
    @Bindable var state: CoverState

    var body: some View {
        Image(uiImage: state.picture).resizable().scaledToFill().frame(width: 60, height: 60).clipped()
            .imageZoomSource("a", in: "cover", cornerRadius: 12)
            .fullScreenCover(isPresented: $state.open) {
                ImageZoomCover("a", in: "cover", onClosed: { state.open = false }) { close in
                    CoverPage(state: state).onAppear { state.close = { close(true) } }
                }
            }
    }
}

private struct CoverPage: View {
    let state: CoverState
    @Environment(\.imageZoomFlying) private var flying

    var body: some View {
        Color.black.overlay { Image(uiImage: state.picture).resizable().scaledToFit().imageZoomPicture(state.picture) }
            .onChange(of: flying, initial: true) { state.pictureIsFlying = flying }
    }
}
