import AppIntents
import FondationKit
import FondationWidgetCore
import Foundation

// App Intents of the iPhone, iPad and Mac apps (#3). This folder is compiled in both apps. Each app has
// one `AppShortcutHost` (MobileShortcutHost, MacShortcutHost) that sends, answers and opens through the
// paths its own screens use; this file only reads the Mac, through the shared DaemonClient.

@MainActor
enum ShortcutService {
    static var host: AppShortcutHost { AppShortcutHost.shared }

    /// Time given to a Mac that does not answer yet: a cold launch opens its tunnel first. Shortcuts
    /// stops an action after about 30 seconds.
    static var patience: TimeInterval = 9 // shorter in tests

    static func get<T: Decodable>(_ path: String, as type: T.Type, patience: TimeInterval? = nil) async throws -> T {
        if let blocked = host.blocked { throw blocked }
        let deadline = Date().addingTimeInterval(patience ?? Self.patience)
        while true {
            var request = URLRequest(url: host.baseURL.appendingPathComponent(path))
            request.timeoutInterval = 6
            var status: Int?
            if let (data, response) = try? await DaemonClient.shared.data(for: request) {
                status = (response as? HTTPURLResponse)?.statusCode
                if ShortcutFailure.of(status: status) == nil, let value = try? JSONDecoder().decode(T.self, from: data) { return value }
            }
            let failure = ShortcutFailure.of(status: status) ?? .unreachable
            guard failure == .unreachable, Date() < deadline, !Task.isCancelled else { throw failure }
            try await Task.sleep(for: .milliseconds(700))
        }
    }

    /// The Mac's chats and projects as they are now.
    static func directory(agents: Bool = false) async throws -> ShortcutDirectory {
        let base = host.baseURL
        let shell = try await get("api/shell", as: ShellSnapshot.self)
        let providers = agents ? try await get("api/providers", as: [ProviderInstanceStatus].self) : []
        var fresh = ShortcutDirectory(base: base, shell: shell, providers: providers)
        if !agents { fresh.agents = ShortcutDirectory.saved(for: base)?.agents ?? [] }
        fresh.save()
        return fresh
    }

    /// The last list this device saw of the Mac in use.
    static var saved: ShortcutDirectory? { ShortcutDirectory.saved(for: host.baseURL) }

    /// One chat as the Mac holds it, active or settled.
    static func thread(_ id: String) async throws -> ThreadSummary {
        try await get("api/threads/\(id)", as: TimelinePage.self).thread
    }

    /// For pickers: the Mac's list, else the last one this device saw.
    static func known(agents: Bool = false) async throws -> ShortcutDirectory {
        do { return try await directory(agents: agents) } catch {
            guard let saved = ShortcutDirectory.saved(for: host.baseURL) else { throw error }
            return saved
        }
    }

    /// Every approval that waits for an answer, read from the chats that ask.
    static func requests() async throws -> [ShortcutRequest] {
        var found: [ShortcutRequest] = []
        for chat in try await directory().chats(.needsYou, limit: 12) {
            found += try await requests(inChat: chat.id, title: chat.title)
        }
        return found
    }

    static func requests(inChat id: String, title: String) async throws -> [ShortcutRequest] {
        let page = try await get("api/threads/\(id)", as: TimelinePage.self, patience: 4)
        return ShortcutRequest.open(in: page.items, threadId: id, chatTitle: title)
    }

    /// The text of a message, or why it cannot go.
    static func message(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ShortcutFailure.emptyMessage }
        return text
    }
}
