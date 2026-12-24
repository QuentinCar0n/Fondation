import Foundation

// Artifacts (#30, #31, #32) and media (#29) of a conversation, as the daemon sends them.
// Contract: docs/specs/2026-12-23-artifacts-and-media.md.

/// The artifact of an `html_visual` item: its identity and state, next to the page the item carries.
public struct ArtifactCardDTO: Codable, Sendable, Equatable, Hashable {
    /// `art_...`: stable for the life of the artifact.
    public let id: String
    /// See `contentKind`.
    public let kind: String
    /// See `phase`.
    public let state: String
    /// The version `html` holds, 0 while there is none.
    public let version: Int
    /// Versions that can still be read.
    public let versionCount: Int
    /// Why the last attempt failed, one plain sentence. Only in `failed`.
    public let error: String?
    /// `fondation`, or `own` for a page with its own identity.
    public let design: String

    enum CodingKeys: String, CodingKey {
        case id, kind, state, version, error, design
        case versionCount = "version_count"
    }

    public init(id: String, kind: String, state: String, version: Int, versionCount: Int,
                error: String? = nil, design: String = "fondation") {
        self.id = id
        self.kind = kind
        self.state = state
        self.version = version
        self.versionCount = versionCount
        self.error = error
        self.design = design
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "page"
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "ready"
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        versionCount = try c.decodeIfPresent(Int.self, forKey: .versionCount) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error)
        design = try c.decodeIfPresent(String.self, forKey: .design) ?? "fondation"
    }
}

public extension ArtifactCardDTO {
    enum Phase: Sendable, Equatable { case creating, ready, updating, failed }

    /// An unknown state reads as ready: the page is there, it is shown.
    var phase: Phase {
        switch state {
        case "creating": .creating
        case "updating": .updating
        case "failed": .failed
        default: .ready
        }
    }

    var contentKind: ArtifactKind { ArtifactKind(rawValue: kind) ?? .page }
    /// There is a page to draw.
    var hasPage: Bool { version > 0 }
}

/// What an artifact holds. An unknown value reads as a page.
public enum ArtifactKind: String, Sendable, CaseIterable {
    case page, report, chart, table, diagram, dashboard, form, app

    public var title: String {
        switch self {
        case .page: "Page"
        case .report: "Report"
        case .chart: "Chart"
        case .table: "Table"
        case .diagram: "Diagram"
        case .dashboard: "Dashboard"
        case .form: "Form"
        case .app: "App"
        }
    }
}

/// `GET /api/artifacts/{id}`: state and versions, oldest first.
public struct ArtifactDetailDTO: Codable, Sendable, Equatable {
    public struct Version: Codable, Sendable, Equatable, Identifiable {
        public let version: Int
        public let title: String
        public let heightPx: Int?
        public let createdAtMs: Int64
        /// What changed, in a few words.
        public let note: String?
        public var id: Int { version }

        enum CodingKeys: String, CodingKey {
            case version, title, note
            case heightPx = "height_px"
            case createdAtMs = "created_at_ms"
        }
    }

    public let id: String
    public let title: String
    public let state: String
    public let version: Int
    public let versions: [Version]
}

/// `GET /api/artifacts/{id}/versions/{n}`: one version, with its page.
public struct ArtifactVersionDTO: Codable, Sendable, Equatable {
    public let version: Int
    public let title: String
    public let createdAtMs: Int64
    public let html: String

    enum CodingKeys: String, CodingKey {
        case version, title, html
        case createdAtMs = "created_at_ms"
    }
}

/// One image, video or audio file of a `media` item (#29). What is needed to reserve the space is
/// here; the bytes come from `GET /api/media/files/{hash}/{filename}`.
public struct MediaFileDTO: Codable, Sendable, Equatable, Hashable {
    /// `image`, `video` or `audio`.
    public let mediaType: String
    public let hashBlake3: String
    public let filename: String
    public let mime: String
    public let sizeBytes: UInt64
    /// Displayed size in pixels, rotation applied. Always there for an image; may be missing for a video.
    public let width: Int?
    public let height: Int?
    public let durationMs: UInt64?
    public let caption: String?
    /// What the file shows, for VoiceOver.
    public let alt: String?
    /// Still picture of a video.
    public let poster: AssetRef?
    /// Loudness of an audio file from start to end, 0 to 100. Empty when it could not be made.
    public let waveform: [Int]

    enum CodingKeys: String, CodingKey {
        case filename, mime, width, height, caption, alt, poster, waveform
        case mediaType = "media_type"
        case hashBlake3 = "hash_blake3"
        case sizeBytes = "size_bytes"
        case durationMs = "duration_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mediaType = try c.decode(String.self, forKey: .mediaType)
        hashBlake3 = try c.decode(String.self, forKey: .hashBlake3)
        filename = try c.decode(String.self, forKey: .filename)
        mime = try c.decode(String.self, forKey: .mime)
        sizeBytes = try c.decodeIfPresent(UInt64.self, forKey: .sizeBytes) ?? 0
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        durationMs = try c.decodeIfPresent(UInt64.self, forKey: .durationMs)
        caption = try c.decodeIfPresent(String.self, forKey: .caption)
        alt = try c.decodeIfPresent(String.self, forKey: .alt)
        poster = try c.decodeIfPresent(AssetRef.self, forKey: .poster)
        waveform = try c.decodeIfPresent([Int].self, forKey: .waveform) ?? []
    }

    /// Contract: `alt`, else the caption, else the filename.
    public var accessibilityText: String {
        [alt, caption].compactMap { $0 }.first { !$0.isEmpty } ?? filename
    }
}
