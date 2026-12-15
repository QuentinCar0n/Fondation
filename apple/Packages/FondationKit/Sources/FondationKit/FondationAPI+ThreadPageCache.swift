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
