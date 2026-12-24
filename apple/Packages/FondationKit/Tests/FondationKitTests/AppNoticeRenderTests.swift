#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// Renders the notice surfaces to PNG for review. Inert unless `FONDATION_RENDER_NOTICES`
/// names an output folder.
@MainActor
@Suite struct AppNoticeRenderTests {
    @Test func renderNoticeSurfaces() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_NOTICES"] else { return }
        let center = NoticeCenter(defaults: UserDefaults(suiteName: "render.\(UUID().uuidString)")!)
        center.post(AppNotice(id: AppNoticeID.remoteDesktop("r1"), kind: .remoteDesktopConsent,
                              title: "Alex's iPhone wants to control this Mac",
                              body: "Through Fondation Connect. Screen, pointer and keyboard.", source: "Alex's iPhone"))
        center.post(AppNotice(id: AppNoticeID.accountDevice("d1", code: "783A-MRRV-TGP8-1"), kind: .deviceApproval,
                              title: "iPad wants to join your Fondation account",
                              body: AppNotice.compareBody("783A-MRRV-TGP8-1"), source: "iPad", code: "783A-MRRV-TGP8-1"))
        center.post(AppNotice(id: AppNoticeID.pairRequest("p1"), kind: .pairingRequest,
                              title: "Pixel 9 wants to connect to Studio", body: AppNotice.compareBody("120-554"), code: "120-554"))
        center.resolve(notice: AppNoticeID.pairRequest("p1"), outcome: AppNoticeAction.deny.id)
        center.post(AppNotice(id: AppNoticeID.connection("current"), kind: .connection, title: "Studio is unreachable",
                              body: "Fondation reconnects on its own.", alert: false))

        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let first = center.appBook.banners.first!
            let banner = AppNoticeCard(notice: first, center: center, banner: true, more: center.appBook.banners.count - 1)
                .frame(width: 460)
                .padding(24)
                .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.94))
                .environment(\.colorScheme, scheme)
            try write(banner, to: "\(dir)/mac-banner-\(suffix).png", scheme: scheme)

            let inbox = NoticeInboxPanel(center: center) {}
                .frame(width: 380)
                .background(scheme == .dark ? Color(white: 0.16) : Color.white, in: RoundedRectangle(cornerRadius: 20))
                .padding(24)
                .background(scheme == .dark ? Color(white: 0.08) : Color(white: 0.9))
                .environment(\.colorScheme, scheme)
            try write(inbox, to: "\(dir)/mac-inbox-\(suffix).png", scheme: scheme)

            let bell = HStack(spacing: 12) { NoticeInboxButton(center: center, size: 16) }
                .padding(16)
                .background(scheme == .dark ? Color(white: 0.12) : Color.white)
                .environment(\.colorScheme, scheme)
            try write(bell, to: "\(dir)/mac-bell-\(suffix).png", scheme: scheme)
        }
    }

    private func write<V: View>(_ view: V, to path: String, scheme: ColorScheme) throws {
        let r = ImageRenderer(content: view.environment(\.noticeStaticRender, true))
        r.scale = 2
        guard let image = r.nsImage, let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else {
            Issue.record("render failed: \(path)")
            return
        }
        try png.write(to: URL(fileURLWithPath: path))
    }
}
#endif
