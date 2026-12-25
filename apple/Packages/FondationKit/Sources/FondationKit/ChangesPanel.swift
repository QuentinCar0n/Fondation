import Foundation

/// What the changes panel shows: the changes of the open chat. Without one (a new chat before its first
/// message) there is nothing to load, so it has no changes. The last answer can be about a chat that was
/// open before, or about one that the host no longer has: its changes and its failure stay with that chat.
extension FondationStoreViewModel {
    public var panelDiffs: [DiffFile] { selectedThreadId == nil ? [] : currentDiffs }
    public var panelDiffLoading: Bool { selectedThreadId != nil && diffLoading }
    public var panelDiffFailed: Bool { selectedThreadId != nil && diffLoadFailed }
}
