import AVFoundation
import UniformTypeIdentifiers

/// Lets a player read a media file through `MediaFileCache` (#29). `AVURLAsset` cannot use the
/// app's credentials by itself: the asset gets an address no one else serves, and every range the
/// player asks becomes a ranged request of the app's own client.
final class MediaStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "fondation-media"
    private static let queue = DispatchQueue(label: "fondation.media.stream")
    nonisolated(unsafe) private static var owner: UInt8 = 0

    private let ref: MediaFileRef
    private let cache: MediaFileCache
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var lastFailure: MediaFileError?

    init(_ ref: MediaFileRef, cache: MediaFileCache) {
        self.ref = ref
        self.cache = cache
    }

    /// The file on disk once it is whole, else the stream.
    static func asset(_ ref: MediaFileRef, cache: MediaFileCache = .shared) -> AVURLAsset {
        cache.touch(ref)
        if let here = cache.ready(ref) { return AVURLAsset(url: here) }
        var address = URLComponents(url: ref.url, resolvingAgainstBaseURL: false)
        address?.scheme = scheme
        let asset = AVURLAsset(url: address?.url ?? ref.url)
        let stream = MediaStream(ref, cache: cache)
        asset.resourceLoader.setDelegate(stream, queue: queue)
        // The loader does not keep its delegate.
        objc_setAssociatedObject(asset, &owner, stream, .OBJC_ASSOCIATION_RETAIN)
        return asset
    }

    static func asset(_ file: MediaFile, cache: MediaFileCache = .shared) -> AVURLAsset {
        switch file.place {
        case .daemon(let ref): asset(ref, cache: cache)
        case .url(let url): AVURLAsset(url: url)
        // The engine says that the file is elsewhere before it asks for this.
        case .host(let path): AVURLAsset(url: URL(fileURLWithPath: path))
        }
    }

    /// Why the last read of `asset` failed, in the daemon's words: a player only says "unknown error".
    static func failure(of asset: AVAsset?) -> MediaFileError? {
        guard let asset, let stream = objc_getAssociatedObject(asset, &owner) as? MediaStream else { return nil }
        return stream.lock.withLock { stream.lastFailure }
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let key = ObjectIdentifier(request), box = UncheckedBox(request)
        // The request stays alive in its task, so its identity is free again only once it is removed.
        lock.withLock {
            tasks[key] = Task { [self] in
                await serve(box.value)
                lock.withLock { tasks[key] = nil }
            }
        }
        return true
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        lock.withLock { tasks.removeValue(forKey: ObjectIdentifier(request)) }?.cancel()
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) async {
        do {
            let size = try await cache.size(ref)
            if let info = request.contentInformationRequest {
                info.contentType = try contentType(allowed: info.allowedContentTypes ?? [])
                info.contentLength = size
                info.isByteRangeAccessSupported = true
            }
            if let data = request.dataRequest {
                var at = data.requestedOffset
                // The length can be the largest number there is.
                let end = data.requestsAllDataToEndOfResource ? size : at + min(max(size - at, 0), Int64(data.requestedLength))
                while at < end {
                    let bytes = try await cache.bytes(ref, at: at, upTo: Int(clamping: end - at), ahead: end - at > Int64(MediaFileCache.chunk) ? 3 : 0)
                    if Task.isCancelled || request.isCancelled { return }
                    // An answer that ends early would be taken for the end of the file.
                    guard !bytes.isEmpty else { throw MediaFileError.offline }
                    data.respond(with: bytes)
                    at += Int64(bytes.count)
                }
            }
            if !request.isCancelled { request.finishLoading() }
        } catch {
            // The player no longer wants these bytes: their failure says nothing of the file.
            if Task.isCancelled || request.isCancelled { return }
            let failure = MediaFileError.of(error)
            lock.withLock { lastFailure = failure }
            request.finishLoading(with: NSError(domain: "fondation.media", code: 1, userInfo: [NSLocalizedDescriptionKey: failure.message]))
        }
    }

    /// A type outside of `allowed` ends the app: the loader raises an exception.
    private func contentType(allowed: [String]) throws -> String? {
        let type = ref.type ?? UTType(filenameExtension: (ref.name as NSString).pathExtension)
        guard !allowed.isEmpty else { return type?.identifier }
        let same = allowed.first { $0 == type?.identifier } ?? allowed.first { name in
            guard let type, let other = UTType(name) else { return false }
            return type.conforms(to: other) || other.preferredFilenameExtension == type.preferredFilenameExtension
        }
        guard let same else { throw MediaFileError.refused("This file cannot be played.") }
        return same
    }
}
