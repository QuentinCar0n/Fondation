import Foundation
import Observation

// Review guides (T3 `pullRequests.reviewGuide` / `generateReviewGuide`, daemon `review_guide.rs`).
// Shared by the Mac Guide tab and the iOS guide screens: models, calls, and T3's client rules
// (`reviewGuideState`, `stopFilePaths`, `letterStopNotes`, `excerptRows`).

public struct ReviewGuideAttention: Codable, Sendable, Equatable, Hashable {
    /// tradeoff | contract | product | risk | accessibility
    public let kind: String
    public let note: String

    /// T3 `attentionLabels`.
    public var label: String {
        switch kind {
        case "tradeoff": "A tradeoff to weigh"
        case "contract": "A contract to check"
        case "product": "A product call"
        case "risk": "A risk to judge"
        case "accessibility": "An accessibility call"
        default: "Look closely"
        }
    }
}

public struct ReviewGuideExcerpt: Codable, Sendable, Equatable, Hashable {
    public let path: String
    /// new | old
    public let side: String
    public let start: UInt32
    public let end: UInt32
    public let caption: String
}

public struct ReviewGuideFile: Codable, Sendable, Equatable, Hashable {
    public let path: String
    public let note: String?
}

public struct ReviewGuideNote: Codable, Sendable, Equatable, Hashable {
    public let path: String
    public let line: UInt32
    public let title: String
    public let body: String
}

public struct ReviewGuideStop: Codable, Sendable, Equatable, Hashable {
    public let title: String
    public let summary: String
    public let attention: ReviewGuideAttention?
    public let excerpts: [ReviewGuideExcerpt]
    public let files: [ReviewGuideFile]
    public let notes: [ReviewGuideNote]
    public let questions: [String]

    /// T3 `stopFilePaths`: excerpt paths, then file paths, without repeats.
    public var filePaths: [String] {
        var seen = Set<String>()
        return (excerpts.map(\.path) + files.map(\.path)).filter { seen.insert($0).inserted }
    }

    /// T3 `stopSubline` (desktop tour list).
    public var subline: String {
        let n = filePaths.count
        return n == 0 ? "Context, no code" : (n == 1 ? "1 file" : "\(n) files")
    }

    /// T3 `letterStopNotes(stop).lettered`: A, B, C...
    public var letteredNotes: [(marker: String, note: ReviewGuideNote)] {
        notes.enumerated().map { (i, n) in (i < 26 ? String(UnicodeScalar(65 + i)!) : String(i + 1), n) }
    }

    /// Note markers per line inside one excerpt (T3 `letterStopNotes(stop).byExcerpt`).
    public func markers(for excerpt: ReviewGuideExcerpt) -> [UInt32: [String]] {
        var out: [UInt32: [String]] = [:]
        for (marker, n) in letteredNotes where n.path == excerpt.path && n.line >= excerpt.start && n.line <= excerpt.end {
            out[n.line, default: []].append(marker)
        }
        return out
    }
}

public struct ReviewGuideModelSelection: Codable, Sendable, Equatable, Hashable {
    public let instanceId: String
    public let model: String
    enum CodingKeys: String, CodingKey { case instanceId = "instance_id", model }
}

public struct ReviewGuide: Codable, Sendable, Equatable, Hashable {
    public let headSha: String
    public let generatedAt: String
    public let modelSelection: ReviewGuideModelSelection
    public let stops: [ReviewGuideStop]
    enum CodingKeys: String, CodingKey {
        case stops
        case headSha = "head_sha", generatedAt = "generated_at", modelSelection = "model_selection"
    }
}

public struct ReviewGuideRun: Codable, Sendable, Equatable, Hashable {
    /// Running | Failed
    public let tag: String
    public let headSha: String
    public let startedAt: String?
    public let failedAt: String?
    public let detail: String?
    enum CodingKeys: String, CodingKey {
        case tag, detail
        case headSha = "head_sha", startedAt = "started_at", failedAt = "failed_at"
    }
}

public struct ReviewGuideResult: Codable, Sendable, Equatable, Hashable {
    public let guide: ReviewGuide?
    public let run: ReviewGuideRun?
    public let currentHeadSha: String?
    public let enabled: Bool
    enum CodingKeys: String, CodingKey {
        case guide, run, enabled
        case currentHeadSha = "current_head_sha"
    }

    /// T3 `reviewGuideState`.
    public var running: Bool { run?.tag == "Running" }
    public var stale: Bool { guide != nil && currentHeadSha != nil && guide?.headSha != currentHeadSha }
    public var failure: String? { run?.tag == "Failed" && run?.headSha == currentHeadSha ? run?.detail : nil }
}

public struct ReviewGuideSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var model: String?
    public var writerModel: String?
    public var instructions: String
    enum CodingKeys: String, CodingKey {
        case enabled, model, instructions
        case writerModel = "writer_model"
    }
    public init(enabled: Bool, model: String?, writerModel: String?, instructions: String) {
        self.enabled = enabled; self.model = model; self.writerModel = writerModel; self.instructions = instructions
    }
}

/// One line of a guide excerpt, sliced from the pull request's diff (T3 `excerptRows`).
public struct ReviewGuideExcerptRow: Sendable, Equatable, Hashable, Identifiable {
    public var id: Int
    /// add | del | context
    public let kind: String
    public let oldLine: UInt32?
    public let newLine: UInt32?
    public let content: String
}

extension ReviewGuideExcerpt {
    /// The rows of `file` the excerpt covers, inside one hunk. On the new side, deletions just
    /// before the first added line come along; on the old side, additions just after (T3 `wu`).
    public func rows(in file: DiffFile?) -> [ReviewGuideExcerptRow] {
        guard let file else { return [] }
        for hunk in file.hunks {
            let lines = hunk.lines
            func line(_ l: DiffLine) -> UInt32? { side == "new" ? l.newLine : l.oldLine }
            let inRange = { (l: DiffLine) -> Bool in line(l).map { $0 >= start && $0 <= end } ?? false }
            guard var first = lines.firstIndex(where: inRange), var last = lines.lastIndex(where: inRange) else { continue }
            func isAdd(_ i: Int) -> Bool { ["add", "added"].contains(lines[i].kind) }
            func isDel(_ i: Int) -> Bool { ["del", "remove", "removed"].contains(lines[i].kind) }
            if side == "new", isAdd(first) { while first > 0, isDel(first - 1) { first -= 1 } }
            if side == "old", isDel(last) { while last < lines.count - 1, isAdd(last + 1) { last += 1 } }
            return (first...last).map { i in
                let l = lines[i]
                let kind = isAdd(i) ? "add" : (isDel(i) ? "del" : "context")
                return ReviewGuideExcerptRow(id: i, kind: kind, oldLine: l.oldLine, newLine: l.newLine, content: l.content)
            }
        }
        return []
    }
}

private let reviewGuideSession: URLSession = {
    let cfg = URLSessionConfiguration.default
    cfg.timeoutIntervalForRequest = 90
    return URLSession(configuration: cfg)
}()

extension FondationStoreViewModel {
    private func reviewGuideRequest<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil) async throws -> T {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, resp) = try await DaemonClient.shared.data(for: req, via: reviewGuideSession)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
            throw ActivityAPIError(status: status, message: msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// The saved guide and its run (T3 `pullRequests.reviewGuide`).
    public func fetchReviewGuide(projectId: String, number: UInt64) async throws -> ReviewGuideResult {
        try await reviewGuideRequest("api/projects/\(projectId)/prs/\(number)/review-guide")
    }

    /// Starts writing a guide for the current head (T3 `pullRequests.generateReviewGuide`).
    public func generateReviewGuide(projectId: String, number: UInt64) async throws -> ReviewGuideResult {
        try await reviewGuideRequest("api/projects/\(projectId)/prs/\(number)/review-guide", method: "POST")
    }

    public func fetchReviewGuideSettings() async throws -> ReviewGuideSettings {
        try await reviewGuideRequest("api/review-guides/settings")
    }

    @discardableResult
    public func saveReviewGuideSettings(_ s: ReviewGuideSettings) async throws -> ReviewGuideSettings {
        try await reviewGuideRequest("api/review-guides/settings", method: "PUT", body: try JSONEncoder().encode(s))
    }
}

/// One pull request's guide on a client (T3 `useReviewGuide`): the saved answer, a start in
/// flight, a refresh every 5 s while the agent writes, and the start error.
@Observable
@MainActor
public final class ReviewGuideController {
    public let projectId: String
    public let number: UInt64
    public private(set) var data: ReviewGuideResult?
    public private(set) var isPending = true
    public private(set) var starting = false
    /// A failed start (T3 `startError`).
    public private(set) var startError: String?
    /// A failed read (T3 `query.error`); the last good answer is kept.
    public private(set) var error: String?
    /// Writing needs a connection to the daemon (T3 `connected && permitted`).
    public var canWrite: Bool { error == nil || data != nil }
    private weak var store: FondationStoreViewModel?
    private var poll: Task<Void, Never>?

    public init(store: FondationStoreViewModel, projectId: String, number: UInt64) {
        self.store = store
        self.projectId = projectId
        self.number = number
    }

    public var enabled: Bool { data?.enabled ?? true }
    public var guide: ReviewGuide? { data?.guide }
    /// A read failure means the run can no longer be confirmed (T3).
    public var running: Bool { starting || (error == nil && data?.running == true) }

    public func refresh() async {
        guard let store else { return }
        do {
            data = try await store.fetchReviewGuide(projectId: projectId, number: number)
            error = nil
        } catch {
            self.error = (error as? ActivityAPIError)?.message ?? error.localizedDescription
        }
        isPending = false
        schedulePoll()
    }

    public func write() async {
        guard let store, enabled, canWrite, !running else { return }
        starting = true
        startError = nil
        defer { starting = false }
        do {
            data = try await store.generateReviewGuide(projectId: projectId, number: number)
            error = nil
        } catch {
            startError = (error as? ActivityAPIError)?.message ?? "Could not start the review guide."
        }
        schedulePoll()
    }

    public func stop() { poll?.cancel(); poll = nil }

    private func schedulePoll() {
        poll?.cancel()
        guard running else { return }
        poll = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }
}
