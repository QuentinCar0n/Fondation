import SwiftUI

/// The file the Files panel wants to show.
public struct FileRef: Sendable, Equatable {
    public let path: String
    /// The daemon reported binary content (no text to show).
    public let isBinary: Bool
    public let sizeBytes: Int64

    public init(path: String, isBinary: Bool, sizeBytes: Int64 = 0) {
        self.path = path
        self.isBinary = isBinary
        self.sizeBytes = sizeBytes
    }

    /// Lowercased extension ("png", "pdf"...).
    public var ext: String { (path as NSString).pathExtension.lowercased() }
}

/// How a previewer that has both shows the file: rendered (table, diagram, page) or source.
public enum FilePreviewMode: Sendable { case rendered, source }

/// One way to show a file in the Files panel (audit section 7.2). The registry picks the
/// highest score; ties go to the previewer registered first. A built-in previewer the Files panel
/// draws itself returns nil from `makeView`.
@MainActor
public protocol FilePreviewer {
    var id: String { get }
    /// 0 = cannot show this file.
    func score(for file: FileRef) -> Int
    func makeView(file: FileRef, mode: FilePreviewMode) -> AnyView?
    /// Largest file this previewer loads.
    var maxBytes: Int64 { get }
}

public extension FilePreviewer {
    func makeView(file: FileRef, mode: FilePreviewMode) -> AnyView? { nil }
    var maxBytes: Int64 { 50 * 1024 * 1024 }
}

@MainActor
public final class FilePreviewerRegistry {
    public static let shared: FilePreviewerRegistry = {
        let r = FilePreviewerRegistry()
        BuiltinPreviewers.register(in: r)
        return r
    }()

    private(set) var previewers: [any FilePreviewer] = []

    public init() {}

    /// Adds a previewer; an id already registered is ignored (first one kept).
    public func register(_ p: any FilePreviewer) {
        guard !previewers.contains(where: { $0.id == p.id }) else { return }
        previewers.append(p)
    }

    /// The previewer for `file`: highest score, first registered on a tie. Never nil once the
    /// built-ins are in (the "binary" fallback scores every file).
    public func pick(_ file: FileRef) -> (any FilePreviewer)? {
        var best: (any FilePreviewer)?
        var bestScore = 0
        for p in previewers {
            let s = p.score(for: file)
            if s > bestScore { best = p; bestScore = s }
        }
        return best
    }
}
