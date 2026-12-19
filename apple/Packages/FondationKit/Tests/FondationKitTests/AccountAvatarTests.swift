import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FondationKit

@Suite struct AccountAvatarTests {
    @Test func initialsFromNameThenEmail() {
        #expect(AccountAvatarInitials.from(name: "Ada Lovelace", email: "x@y.z") == "AL")
        #expect(AccountAvatarInitials.from(name: "  jean-luc  picard ", email: "") == "JP")
        #expect(AccountAvatarInitials.from(name: "Ada", email: "") == "A")
        #expect(AccountAvatarInitials.from(name: "", email: "grace.hopper@example.test") == "GH")
        #expect(AccountAvatarInitials.from(name: "", email: "linus@example.test") == "L")
        #expect(AccountAvatarInitials.from(name: "", email: "") == "?")
        #expect(AccountAvatarInitials.hue(for: "a") == AccountAvatarInitials.hue(for: "a"))
    }

    @Test func cropFillsViewportAndClampsPan() {
        // 2000x1000 image in a 200 pt viewport: the short side fills it.
        var c = AvatarCrop(imageSize: CGSize(width: 2000, height: 1000), viewport: 200)
        #expect(c.scale == 0.2)
        #expect(c.cropRect == CGRect(x: 500, y: 0, width: 1000, height: 1000))
        // Pan right past the edge: clamped so the left edge of the image stays at the viewport edge.
        c.offset = CGSize(width: 1000, height: 50)
        c.clamp()
        #expect(c.offset == CGSize(width: 100, height: 0))
        #expect(c.cropRect.origin.x == 0)
        // Zoom 2 at the center: a 500 px square in the middle.
        c = AvatarCrop(imageSize: CGSize(width: 2000, height: 1000), viewport: 200, zoom: 2)
        #expect(c.cropRect == CGRect(x: 750, y: 250, width: 500, height: 500))
        // Zoom is bounded.
        c.zoom = 50
        c.clamp()
        #expect(c.zoom == AvatarCrop.maxZoom)
        c.zoom = 0.1
        c.clamp()
        #expect(c.zoom == 1)
    }

    static func image(width: Int, height: Int, rgb: (CGFloat, CGFloat, CGFloat)) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    static func encode(_ img: CGImage, as type: UTType) -> Data? {
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, nil)
        return CGImageDestinationFinalize(dst) ? data as Data : nil
    }

    @Test func heicAndPngBecomeSquareJPEG() throws {
        let src = Self.image(width: 1600, height: 1200, rgb: (0.1, 0.4, 0.9))
        var inputs = [try #require(Self.encode(src, as: .png))]
        if let heic = Self.encode(src, as: .heic) { inputs.append(heic) } // HEIC encoder exists on Apple silicon
        for data in inputs {
            let img = try #require(AvatarImageIO.load(data))
            #expect(img.width == 1600 && img.height == 1200)
            let crop = AvatarCrop(imageSize: CGSize(width: img.width, height: img.height), viewport: 300)
            let jpeg = try #require(AvatarImageIO.croppedJPEG(img, rect: crop.cropRect))
            #expect(jpeg.starts(with: [0xFF, 0xD8]))
            let back = try #require(AvatarImageIO.load(jpeg))
            #expect(back.width == AvatarImageIO.uploadSide && back.height == AvatarImageIO.uploadSide)
        }
        // A small crop is not upscaled.
        let small = try #require(AvatarImageIO.croppedJPEG(src, rect: CGRect(x: 0, y: 0, width: 200, height: 200)))
        #expect(AvatarImageIO.load(small)?.width == 200)
    }

    @Test func cacheKeepsOnlyCurrentEtag() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("avatar-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = AccountAvatarCache(directory: dir)
        cache.save(Data([1]), account: "acc-1", etag: "e1")
        cache.save(Data([9]), account: "acc-2", etag: "e1")
        #expect(cache.load(account: "acc-1", etag: "e1") == Data([1]))
        cache.save(Data([2]), account: "acc-1", etag: "e2")
        #expect(cache.load(account: "acc-1", etag: "e1") == nil)
        #expect(cache.load(account: "acc-1", etag: "e2") == Data([2]))
        #expect(cache.load(account: "acc-2", etag: "e1") == Data([9]))
        // Path traversal in an etag stays inside the folder.
        cache.save(Data([3]), account: "../../x", etag: "../e")
        #expect(cache.file(account: "../../x", etag: "../e").deletingLastPathComponent().path == dir.path)
        cache.purge(account: "acc-1", keeping: nil)
        #expect(cache.load(account: "acc-1", etag: "e2") == nil)
        cache.removeAll()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func profileDecodesWithAndWithoutAvatar() throws {
        let base = """
        {"id":"a","display_name":"","email":"e@x.test","root_device_id":"r","root_fingerprint":"f",
         "identities":[],"device":{"id":"d","status":"approved","approval_code":"1234"}
        """
        let without = try AccountAPI(base: URL(string: "http://x")!).decode(AccountProfile.self, Data((base + "}").utf8))
        #expect(without.avatar == nil)
        let nullAvatar = try AccountAPI(base: URL(string: "http://x")!).decode(AccountProfile.self, Data((base + ",\"avatar\":null}").utf8))
        #expect(nullAvatar.avatar == nil)
        let with = try AccountAPI(base: URL(string: "http://x")!).decode(AccountProfile.self, Data((base + """
        ,"avatar":{"etag":"abc","url":"/v1/account/avatar?v=abc","updated_at":"2026-12-14T10:00:00.123456Z"}}
        """).utf8))
        #expect(with.avatar?.etag == "abc")
        #expect(with.avatar?.url == "/v1/account/avatar?v=abc")
        #expect(with.avatar?.updatedAt != nil)
    }

    @MainActor @Test func syncUsesCacheByEtagAndClearsWithoutAvatar() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("avatar-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // No session: a cache miss cannot download, a cache hit still shows the image.
        let store = AccountStore(serviceURL: URL(string: "http://127.0.0.1:9")!, keys: AccountDeviceKeys(noise: .init(), signing: .init()), sessionData: nil)
        store.avatarCache = AccountAvatarCache(directory: dir)
        let jpeg = try #require(AvatarImageIO.jpeg(Self.image(width: 512, height: 512, rgb: (1, 0, 0))))
        store.avatarCache.save(jpeg, account: "acc", etag: "e1")
        var p = try AccountAPI(base: URL(string: "http://x")!).decode(AccountProfile.self, Data("""
        {"id":"acc","display_name":"Test Person","email":"","root_device_id":"","root_fingerprint":"",
         "identities":[],"device":{"id":"d","status":"approved","approval_code":""},
         "avatar":{"etag":"e1","url":"/v1/account/avatar?v=e1"}}
        """.utf8))
        store.setProfileForTesting(p)
        await store.syncAvatar(p)
        #expect(store.avatarETag == "e1")
        #expect(store.avatarImage?.width == 512)
        #expect(store.avatarInitials == "TP")
        // A new etag not in the cache and no way to download: the old image stays shown.
        p.avatar = AccountAvatarInfo(etag: "e2", url: "/v1/account/avatar?v=e2")
        store.setProfileForTesting(p)
        await store.syncAvatar(p)
        #expect(store.avatarETag == "e1")
        // Removed on another device: the image goes and the cache is purged.
        p.avatar = nil
        store.setProfileForTesting(p)
        await store.syncAvatar(p)
        #expect(store.avatarImage == nil && store.avatarETag == nil)
        #expect(store.avatarCache.load(account: "acc", etag: "e1") == nil)
    }
}
