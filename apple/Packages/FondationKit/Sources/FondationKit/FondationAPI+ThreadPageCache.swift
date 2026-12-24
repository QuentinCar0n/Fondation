import Foundation

// Thread pages shown while the daemon's page is on its way: the copy on disk (iOS, offline-first,
// see ThreadPageCache) or in memory (Mac, see RecentThreadPages), kept current while the thread is
// on screen.

extension FondationStoreViewModel {
    /// Puts the cached transcript of `threadId` on screen when nothing of that thread is shown yet.
    /// Returns true when a cached page is now shown.
    @discardableResult
    public func showCachedPage(threadId: String) -> Bool {
        if currentPage?.thread.id == threadId { return currentPageIsCached }
        if showCreatingPage(threadId) { return false }
        guard let page = recentPage(threadId) ?? ThreadPageCache.load(base: baseURL, threadId: threadId) else { return false }
        settingCachedPage = true
        currentPage = page
        settingCachedPage = false
        return true
    }

    /// The copy in memory, with the thread's state as the sidebar knows it: the chat may have started
    /// or finished a run since the copy was kept, and the composer reads its state from the page.
    private func recentPage(_ threadId: String) -> TimelinePage? {
        guard let page = recentPages.page(threadId) else { return nil }
        guard let now = shell?.activeThreads.first(where: { $0.id == threadId }), now.lastSeq >= page.thread.lastSeq else { return page }
        return TimelinePage(thread: now, items: page.items, hasEarlier: page.hasEarlier,
                            gapBeforeOrdinal: page.gapBeforeOrdinal, totalItems: page.totalItems)
    }

    /// Called by `currentPage`'s didSet. A page from the daemon or the live stream is written to
    /// disk at most every 2 s (the write reads the newest page when it runs). On the Mac, the page
    /// of the thread that leaves the screen stays in memory.
    func currentPageDidChange(from old: TimelinePage?) {
        if ThreadPageCache.keepsInMemory, let old, old.thread.id != currentPage?.thread.id { recentPages.keep(old) }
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

// Preload: after each (re)connect the latest page of the most recent threads is kept (on disk on
// iOS, in memory on the Mac) ahead of time, so a thread the user has not opened on this device yet
// still opens at once from that copy while the daemon's page is on its way.

extension FondationStoreViewModel {
    /// Most recent threads whose latest page is kept ahead of time.
    nonisolated static let preloadThreadCount = 8
    /// Items fetched per preloaded thread: a screenful and a few turns above it.
    nonisolated static let preloadPageLimit = 60

    /// Which threads to preload: the `limit` most recently updated (side chats and the thread on
    /// screen aside, it loads on its own), minus those whose kept copy is already current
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

    /// Fetches and keeps the pages `threadsToPreload` names, one at a time, only while this daemon
    /// stays connected.
    func preloadRecentThreads() async {
        guard let threads = shell?.activeThreads, !threads.isEmpty else { return }
        let base = baseURL
        let selected = selectedThreadId
        let kept = recentPages
        // Reading the copies on disk is not free: off the main thread.
        let ids = await Task.detached(priority: .utility) {
            Self.threadsToPreload(threads, selected: selected, limit: Self.preloadThreadCount) {
                (kept.page($0) ?? ThreadPageCache.load(base: base, threadId: $0))?.thread.lastSeq
            }
        }.value
        for id in ids {
            guard !Task.isCancelled, baseURL == base, isConnected else { return }
            guard let page = await latestPage(id, base: base) else { continue }
            // Opened meanwhile: the page on screen is the one kept (`currentPageDidChange`).
            if currentPage?.thread.id == id { continue }
            if ThreadPageCache.keepsInMemory { recentPages.keep(page) } else { ThreadPageCache.save(page, base: base) }
        }
    }

    /// The page of a thread the user is about to open (the pointer rests on its sidebar row), so the
    /// click shows its messages at once. Nothing happens when the kept copy is already current.
    /// The open thread never changes; clicked while the page was on its way, it shows on arrival.
    public func prefetchThread(_ thread: ThreadSummary) async {
        let id = thread.id
        guard ThreadPageCache.keepsInMemory, currentPage?.thread.id != id, !recentPages.loading.contains(id) else { return }
        if let seq = recentPages.page(id)?.thread.lastSeq, seq >= thread.lastSeq { return }
        let base = baseURL
        recentPages.loading.insert(id)
        let page = await latestPage(id, base: base)
        recentPages.loading.remove(id)
        // Another daemon meanwhile: its pages are not these.
        guard baseURL == base, let page else { return }
        recentPages.keep(page)
        if selectedThreadId == id { showCachedPage(threadId: id) }
    }

    /// The thread is gone from the daemon: forget its copies.
    func forgetCachedPage(threadId: String) {
        recentPages.forget(threadId)
        ThreadPageCache.remove(base: baseURL, threadId: threadId)
    }

    private func latestPage(_ id: String, base: URL) async -> TimelinePage? {
        var comps = URLComponents(url: base.appendingPathComponent("api/threads/\(id)"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "limit", value: "\(Self.preloadPageLimit)")]
        guard let url = comps?.url,
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? await Self.decodePage(data)
    }
}
