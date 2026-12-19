import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Profile image of the Fondation account: crop math, image preparation (any format ImageIO
// reads, HEIC included, becomes a square JPEG before upload), the on-disk cache keyed by the
// service etag, and the shared SwiftUI views (avatar with initials fallback, circular crop).

// MARK: Initials

public enum AccountAvatarInitials {
    /// Up to two initials from the display name, else from the e-mail local part, else "?".
    public static func from(name: String, email: String) -> String {
        let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" }).filter { !$0.isEmpty }
        if let first = words.first {
            var out = String(first.prefix(1))
            if words.count > 1, let last = words.last { out += String(last.prefix(1)) }
            return out.uppercased()
        }
        let local = email.split(separator: "@").first.map(String.init) ?? ""
        let parts = local.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0 == "+" }).filter { !$0.isEmpty }
        if let first = parts.first {
            var out = String(first.prefix(1))
            if parts.count > 1, let second = parts.dropFirst().first { out += String(second.prefix(1)) }
            return out.uppercased()
        }
        return "?"
    }

    /// A stable hue (0..1) per account, for the initials background.
    public static func hue(for seed: String) -> Double {
        var h: UInt32 = 2166136261
        for b in seed.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return Double(h % 360) / 360
    }
}

// MARK: Crop math

/// Circular crop over a square viewport: the image fills the viewport at zoom 1, the user
/// zooms (1...maxZoom) and pans. All values are in viewport points except `imageSize`.
public struct AvatarCrop: Equatable, Sendable {
    public var imageSize: CGSize
    public var viewport: CGFloat
    public var zoom: CGFloat
    public var offset: CGSize
    public static let maxZoom: CGFloat = 6

    public init(imageSize: CGSize, viewport: CGFloat, zoom: CGFloat = 1, offset: CGSize = .zero) {
        self.imageSize = imageSize
        self.viewport = viewport
        self.zoom = zoom
        self.offset = offset
        clamp()
    }

    /// Points per image pixel at the current zoom.
    public var scale: CGFloat {
        let short = max(1, min(imageSize.width, imageSize.height))
        return viewport / short * zoom
    }

    /// The image as displayed, in points.
    public var displayedSize: CGSize { CGSize(width: imageSize.width * scale, height: imageSize.height * scale) }

    /// Keeps the zoom in range and the viewport covered by the image.
    public mutating func clamp() {
        zoom = min(max(zoom, 1), Self.maxZoom)
        let d = displayedSize
        let mx = max(0, (d.width - viewport) / 2), my = max(0, (d.height - viewport) / 2)
        offset = CGSize(width: min(max(offset.width, -mx), mx), height: min(max(offset.height, -my), my))
    }

    /// The square of the image (in pixels) under the viewport.
    public var cropRect: CGRect {
        let d = displayedSize
        let side = viewport / scale
        let x = ((d.width - viewport) / 2 - offset.width) / scale
        let y = ((d.height - viewport) / 2 - offset.height) / scale
        return CGRect(x: x, y: y, width: side, height: side).integral.intersection(CGRect(origin: .zero, size: imageSize))
    }
}

// MARK: Image preparation

public enum AvatarImageIO {
    /// Largest side kept when an image is opened for cropping.
    public static let workingSide = 3000
    /// Side of the JPEG uploaded to the service (it builds 512, 128 and 64 from it).
    public static let uploadSide = 1024

    /// Decodes any image ImageIO reads (PNG, JPEG, HEIC, WebP...), with its EXIF orientation
    /// applied and its longest side bounded.
    public static func load(_ data: Data, maxSide: Int = workingSide) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Crops `image` to `rect` (pixels), scales it to at most `side` and encodes a JPEG.
    /// The result carries no metadata.
    public static func croppedJPEG(_ image: CGImage, rect: CGRect, side: Int = uploadSide, quality: CGFloat = 0.9) -> Data? {
        guard let cropped = image.cropping(to: rect) else { return nil }
        let out = max(1, min(side, Int(rect.width.rounded())))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: out, height: out))
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: out, height: out))
        guard let scaled = ctx.makeImage() else { return nil }
        return jpeg(scaled, quality: quality)
    }

    public static func jpeg(_ image: CGImage, quality: CGFloat = 0.9) -> Data? {
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return data as Data
    }
}

// MARK: Cache

/// On-disk cache of the account image, one file per account and etag. A new etag replaces
/// the old file; sign-out empties the cache.
public struct AccountAvatarCache: Sendable {
    public var directory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
            let bundle = Bundle.main.bundleIdentifier ?? "fondation"
            self.directory = base.appendingPathComponent(bundle, isDirectory: true).appendingPathComponent("AccountAvatars", isDirectory: true)
        }
    }

    private static func safe(_ s: String) -> String {
        String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" }.prefix(64))
    }

    func file(account: String, etag: String) -> URL {
        directory.appendingPathComponent("\(Self.safe(account))-\(Self.safe(etag)).jpg")
    }

    public func load(account: String, etag: String) -> Data? {
        try? Data(contentsOf: file(account: account, etag: etag))
    }

    /// Writes the image and removes every other image of the account.
    public func save(_ data: Data, account: String, etag: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = file(account: account, etag: etag)
        try? data.write(to: target, options: .atomic)
        purge(account: account, keeping: etag)
    }

    public func purge(account: String, keeping etag: String?) {
        let prefix = Self.safe(account) + "-"
        let keep = etag.map { file(account: account, etag: $0).lastPathComponent }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(prefix) && name != keep {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: Views

/// Round avatar: the image when there is one, else initials on a tinted disc.
public struct AccountAvatarBadge: View {
    public var image: CGImage?
    public var initials: String
    public var seed: String
    public var size: CGFloat

    public init(image: CGImage?, initials: String, seed: String, size: CGFloat) {
        self.image = image
        self.initials = initials
        self.seed = seed
        self.size = size
    }

    public var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                Circle().fill(Color(hue: AccountAvatarInitials.hue(for: seed), saturation: 0.45, brightness: 0.62))
                Text(initials)
                    .font(.system(size: max(8, size * 0.38), weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .padding(size * 0.12)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
        .accessibilityElement()
        .accessibilityLabel(image == nil ? "Profile initials \(initials)" : "Profile photo")
    }
}

/// The signed-in account's avatar, read from the store (image or initials).
public struct AccountAvatarView: View {
    var store: AccountStore
    var size: CGFloat

    public init(store: AccountStore, size: CGFloat) {
        self.store = store
        self.size = size
    }

    public var body: some View {
        AccountAvatarBadge(image: store.avatarImage, initials: store.avatarInitials,
                           seed: store.profile?.id ?? store.session?.accountID ?? "", size: size)
    }
}

/// Circular crop: drag to move, pinch, scroll or slider to zoom. Returns a square JPEG.
public struct AvatarCropView: View {
    let image: CGImage
    let onCancel: () -> Void
    let onDone: (Data) -> Void
    @State private var crop: AvatarCrop
    @State private var dragStart: CGSize?
    @State private var zoomStart: CGFloat?
    private let viewport: CGFloat

    public init(image: CGImage, viewport: CGFloat = 280, onCancel: @escaping () -> Void, onDone: @escaping (Data) -> Void) {
        self.image = image
        self.viewport = viewport
        self.onCancel = onCancel
        self.onDone = onDone
        _crop = State(initialValue: AvatarCrop(imageSize: CGSize(width: image.width, height: image.height), viewport: viewport))
    }

    public var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: crop.displayedSize.width, height: crop.displayedSize.height)
                    .offset(crop.offset)
                    .frame(width: viewport, height: viewport)
                    .clipped()
                // Dim outside the circle, keep the circle clear.
                Rectangle()
                    .fill(Color.black.opacity(0.5))
                    .mask {
                        Rectangle().overlay(Circle().blendMode(.destinationOut)).compositingGroup()
                    }
                    .allowsHitTesting(false)
                Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5).allowsHitTesting(false)
            }
            .frame(width: viewport, height: viewport)
            .contentShape(Rectangle())
            .gesture(drag.simultaneously(with: magnify))
            .accessibilityLabel("Photo crop area")

            HStack(spacing: 10) {
                Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
                Slider(value: Binding(get: { crop.zoom }, set: { crop.zoom = $0; crop.clamp() }), in: 1...AvatarCrop.maxZoom)
                    .accessibilityLabel("Zoom")
                Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
            }
            .frame(width: viewport)

            HStack {
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Use Photo") {
                    if let data = AvatarImageIO.croppedJPEG(image, rect: crop.cropRect) { onDone(data) }
                }
                .keyboardShortcut(.defaultAction)
                .fAccentProminentButton(glass: false)
            }
            .frame(width: viewport)
        }
        .padding(24)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let start = dragStart ?? crop.offset
                dragStart = start
                crop.offset = CGSize(width: start.width + v.translation.width, height: start.height + v.translation.height)
                crop.clamp()
            }
            .onEnded { _ in dragStart = nil }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { v in
                let start = zoomStart ?? crop.zoom
                zoomStart = start
                crop.zoom = start * v.magnification
                crop.clamp()
            }
            .onEnded { _ in zoomStart = nil }
    }
}
