import Foundation

/// "All environments" or one environment: the environment filter of a thread list (T3 ThreadListFilters).
/// A thread belongs to the environment whose daemon listed it.
public struct ThreadEnvironmentScope: Equatable, Sendable {
    public struct Option: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    /// nil: every environment.
    public private(set) var environmentId: String?

    public init(environmentId: String? = nil) { self.environmentId = environmentId }

    public static let all = ThreadEnvironmentScope()
    public static let allLabel = "All environments"

    public var isAll: Bool { environmentId == nil }

    /// Whether threads listed by `environmentId` pass the filter.
    public func includes(_ environmentId: String?) -> Bool {
        self.environmentId == nil || self.environmentId == environmentId
    }

    /// Text of the filter chip: the chosen environment's name, else "All environments".
    public func label(_ options: [Option]) -> String {
        guard let id = environmentId else { return Self.allLabel }
        return options.first { $0.id == id }?.name ?? Self.allLabel
    }

    /// A scope on an environment that is no longer offered (switched away, unpaired) falls back to all,
    /// so the list never stays empty because of a choice the user can no longer see.
    public func validated(_ options: [Option]) -> ThreadEnvironmentScope {
        guard let id = environmentId, options.contains(where: { $0.id == id }) else { return .all }
        return self
    }
}
