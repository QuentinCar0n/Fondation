import Foundation

// Offline-first thread pages (see ThreadPageCache): show the copy on disk while the daemon's page
// is on its way, and keep that copy current while the thread is on screen.

extension FondationStoreViewModel {
    /// Puts the cached transcript of `threadId` on screen when nothing of that thread is shown yet.
    /// Returns true when a cached page is now shown.
    @discardableResult
    public func showCachedPage(threadId: String) -> Bool {
        if currentPage?.thread.id == threadId { return currentPageIsCached }
        guard let page = ThreadPageCache.load(base: baseURL, threadId: threadId) else { return false }
        settingCachedPage = true
        currentPage = page
        settingCachedPage = false
        return true
    }

    /// Called by `currentPage`'s didSet. A page from the daemon or the live stream is written to
    /// disk at most every 2 s (the write reads the newest page when it runs).
    func currentPageDidChange() {
        let cached = settingCachedPage && currentPage != nil
        if currentPageIsCached != cached { currentPageIsCached = cached }
        guard ThreadPageCache.enabled, !currentPageIsCached, currentPage != nil, pageCacheWrite == nil else { return }
        pageCacheWrite = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            self.pageCacheWrite = nil
            if let page = self.currentPage, !self.currentPageIsCached {
                ThreadPageCache.save(page, base: self.baseURL)
            }
        }
    }
}

// Preload: after each (re)connect the latest page of the most recent threads is written to disk
// ahead of time, so a thread the user has not opened on this device yet still opens at once from
// that copy while the connection comes back (relay tunnel reopening, Mac waking up).

extension FondationStoreViewModel {
    /// Most recent threads whose latest page is kept on disk ahead of time.
    nonisolated static let preloadThreadCount = 8
    /// Items fetched per preloaded thread: a screenful and a few turns above it.
    nonisolated static let preloadPageLimit = 60

    /// Which threads to preload: the `limit` most recently updated (side chats and the thread on
    /// screen aside, it loads on its own), minus those whose copy on disk is already current
    /// (`cachedSeq` returns the `last_seq` of the saved copy, nil when there is none).
    nonisolated static func threadsToPreload(_ threads: [ThreadSummary], selected: String?, limit: Int,
                                             cachedSeq: (String) -> UInt64?) -> [String] {
        let recent = threads
            .filter { $0.isSideChat != true && $0.id != selected }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
            .prefix(limit)
        return recent.compactMap { t in
            if let seq = cachedSeq(t.id), seq >= t.lastSeq { return nil }
            return t.id
        }
    }

    /// Fetches and saves the pages `threadsToPreload` names, one at a time. iOS only (the Mac
    /// talks to a daemon on the same machine), and only while this daemon stays connected.
    func preloadRecentThreads() async {
        guard ThreadPageCache.enabled, let threads = shell?.activeThreads, !threads.isEmpty else { return }
        let base = baseURL
        let selected = selectedThreadId
        // Reading the copies on disk is not free: off the main thread.
        let ids = await Task.detached(priority: .utility) {
            Self.threadsToPreload(threads, selected: selected, limit: Self.preloadThreadCount) {
                ThreadPageCache.load(base: base, threadId: $0)?.thread.lastSeq
            }
        }.value
        for id in ids {
            guard !Task.isCancelled, baseURL == base, isConnected else { return }
            var comps = URLComponents(url: base.appendingPathComponent("api/threads/\(id)"), resolvingAgainstBaseURL: false)
            comps?.queryItems = [URLQueryItem(name: "limit", value: "\(Self.preloadPageLimit)")]
            guard let url = comps?.url,
                  let (data, resp) = try? await session.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let page = try? await Self.decodePage(data) else { continue }
            // Opened meanwhile: the page on screen is the one kept (`currentPageDidChange`).
            if currentPage?.thread.id == id { continue }
            ThreadPageCache.save(page, base: base)
        }
    }
}
