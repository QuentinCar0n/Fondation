import Foundation
import SwiftUI

// Release notes shown in the "What's New" sheet on iPhone, iPad and Mac.
//
// Source of truth: `release-notes.json` next to this file, written by hand from the user-facing
// parts of CHANGELOG.md (plain language, no CI or internal items). One edition per app version:
// `scripts/check-release-notes.sh` warns when VERSION moves past the newest edition.

/// Which app reads an item. An item without `platforms` is shown everywhere.
public enum ReleasePlatform: String, Codable, Sendable, CaseIterable {
    case ios, mac

    #if os(macOS)
    public static let current: ReleasePlatform = .mac
    #else
    public static let current: ReleasePlatform = .ios
    #endif
}

/// One change, in one sentence a user understands.
public struct ReleaseNoteItem: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case new, improved, fixed

        /// Section title in the sheet.
        public var title: String {
            switch self {
            case .new: "New"
            case .improved: "Improved"
            case .fixed: "Fixed"
            }
        }

        /// Symbol of the section header.
        public var symbol: String {
            switch self {
            case .new: "sparkles"
            case .improved: "arrow.up.circle"
            case .fixed: "checkmark.seal"
            }
        }
    }

    public var kind: Kind
    /// SF Symbol name, always set (it stands in when there is no image).
    public var symbol: String
    /// Optional thumbnail in FondationKit's WhatsNew.xcassets, e.g. `WhatsNew/bots`.
    public var image: String?
    public var title: String
    public var detail: String
    /// Optional deep link the app knows how to open (`bots`, `settings/about`...).
    public var link: String?
    public var platforms: [ReleasePlatform]?

    public var id: String { "\(kind.rawValue).\(title)" }

    public func shows(on platform: ReleasePlatform) -> Bool {
        platforms?.contains(platform) ?? true
    }

    public init(kind: Kind, symbol: String, image: String? = nil, title: String, detail: String,
                link: String? = nil, platforms: [ReleasePlatform]? = nil) {
        self.kind = kind
        self.symbol = symbol
        self.image = image
        self.title = title
        self.detail = detail
        self.link = link
        self.platforms = platforms
    }
}

/// The hero of an edition: one change worth a picture.
public struct ReleaseHighlight: Codable, Hashable, Sendable {
    public var image: String?
    public var symbol: String
    public var title: String
    public var detail: String
    public var link: String?

    public init(image: String? = nil, symbol: String, title: String, detail: String, link: String? = nil) {
        self.image = image
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.link = link
    }
}

/// The notes of one app version.
public struct ReleaseEdition: Codable, Hashable, Sendable, Identifiable {
    /// Marketing version (CFBundleShortVersionString, the VERSION file).
    public var version: String
    /// Seen marker. Change it when the notes change, so the sheet shows again.
    public var id: String
    /// Release day, `yyyy-MM-dd`.
    public var date: String?
    /// One line under the title.
    public var subtitle: String?
    public var highlight: ReleaseHighlight?
    public var items: [ReleaseNoteItem]

    public init(version: String, id: String, date: String? = nil, subtitle: String? = nil,
                highlight: ReleaseHighlight? = nil, items: [ReleaseNoteItem]) {
        self.version = version
        self.id = id
        self.date = date
        self.subtitle = subtitle
        self.highlight = highlight
        self.items = items
    }

    /// Non-empty sections in display order (New, Improved, Fixed) for one platform.
    public func sections(for platform: ReleasePlatform = .current) -> [(kind: ReleaseNoteItem.Kind, items: [ReleaseNoteItem])] {
        ReleaseNoteItem.Kind.allCases.compactMap { kind in
            let items = items.filter { $0.kind == kind && $0.shows(on: platform) }
            return items.isEmpty ? nil : (kind, items)
        }
    }
}

/// Every edition, newest first.
public struct ReleaseNotes: Codable, Hashable, Sendable {
    public var editions: [ReleaseEdition]

    public init(editions: [ReleaseEdition]) { self.editions = editions }

    /// The edition of an app version: the newest edition at or below it, so a patch release
    /// (0.2.1) keeps the notes of its feature release (0.2.0). Nil when every edition is newer.
    public func edition(for appVersion: String) -> ReleaseEdition? {
        editions
            .filter { SemanticVersion($0.version) <= SemanticVersion(appVersion) }
            .max { SemanticVersion($0.version) < SemanticVersion($1.version) }
    }

    /// The notes bundled with FondationKit (`release-notes.json`). Empty if the file is missing or
    /// does not decode: the sheet then never shows, the app never crashes on bad notes.
    public static let bundled: ReleaseNotes = {
        guard let url = Bundle.module.url(forResource: "release-notes", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return ReleaseNotes(editions: []) }
        return (try? decode(data)) ?? ReleaseNotes(editions: [])
    }()

    public static func decode(_ data: Data) throws -> ReleaseNotes {
        try JSONDecoder().decode(ReleaseNotes.self, from: data)
    }
}

/// `1.2.3` compared number by number. Missing or non-numeric parts count as 0.
public struct SemanticVersion: Comparable, Sendable {
    public let parts: [Int]

    public init(_ raw: String) {
        let core = raw.split(whereSeparator: { $0 == "-" || $0 == "+" || $0 == " " }).first.map(String.init) ?? raw
        parts = core.split(separator: ".").map { Int($0) ?? 0 }
    }

    public static func < (a: SemanticVersion, b: SemanticVersion) -> Bool {
        let n = max(a.parts.count, b.parts.count)
        for i in 0..<n {
            let x = i < a.parts.count ? a.parts[i] : 0
            let y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: SemanticVersion, b: SemanticVersion) -> Bool { !(a < b) && !(b < a) }
}

public extension Image {
    /// A release-notes picture from FondationKit's WhatsNew.xcassets (`WhatsNew/hero`...).
    static func releaseNote(_ name: String) -> Image { Image(name, bundle: .module) }
}
