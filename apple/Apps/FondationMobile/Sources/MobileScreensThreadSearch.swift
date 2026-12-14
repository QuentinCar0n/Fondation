import FondationKit
import SwiftUI

// [ios-screens] T3 `features/home/HomeScreen.tsx` (useThreadListSearchMatches) et
// `features/home/useThreadSearchHistory.ts` :
// - la recherche de l'accueil filtre les titres ET cherche dans les messages des fils (serveur) ;
// - états : "Searching thread messages…" / Looking for "<q>" in messages., "Search failed" /
//   Couldn't search messages for "<q>". Change the search to try again., "No results" / No threads matching "<q>".
// - historique : menu "Recent searches" (icône horloge) avec les 10 dernières requêtes et
//   "Clear search history" ; une requête est retenue quand on quitte la recherche, qu'on la valide
//   ou qu'on ouvre un fil depuis les résultats.

@MainActor
@Observable
final class MobileThreadSearchHistory {
    static let shared = MobileThreadSearchHistory()
    private let key = "fondation.mobile.threadSearchHistory"
    private(set) var queries: [String]

    private init() {
        queries = UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    /// rememberSearchQuery de T3 : requête en tête, sans doublon, 10 au plus.
    static func remembering(_ history: [String], _ value: String) -> [String] {
        let q = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return history }
        return Array(([q] + history.filter { $0 != q }).prefix(10))
    }

    func remember(_ query: String) {
        let next = Self.remembering(queries, query)
        guard next != queries else { return }
        queries = next
        UserDefaults.standard.set(queries, forKey: key)
    }

    func clear() {
        queries = []
        UserDefaults.standard.set([String](), forKey: key)
    }
}

/// Recherche dans les messages (GET /api/search) avec un état visible, contrairement à store.search.
@MainActor
@Observable
final class MobileThreadMessageSearch {
    enum Phase: Equatable { case idle, pending, failed, done }
    private(set) var phase: Phase = .idle
    private(set) var threadIds: Set<String> = []
    private(set) var query = ""

    func run(_ raw: String, base: URL) async {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        query = q
        guard !q.isEmpty else { phase = .idle; threadIds = []; return }
        phase = .pending
        // Réglage de test (captures) : FONDATION_SEARCH_DELAY_MS ralentit la recherche pour voir l'état en cours.
        let delay = 250 + max(0, UserDefaults.standard.integer(forKey: "FONDATION_SEARCH_DELAY_MS"))
        try? await Task.sleep(for: .milliseconds(delay))
        guard !Task.isCancelled else { return }
        // Réglage de test : FONDATION_SEARCH_FAIL simule l'échec de GET /api/search ("Couldn't search thread messages").
        if UserDefaults.standard.bool(forKey: "FONDATION_SEARCH_FAIL") { phase = .failed; return }
        var comps = URLComponents(url: base.appendingPathComponent("api/search"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "q", value: q)]
        guard let url = comps?.url else { phase = .failed; return }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard !Task.isCancelled else { return }
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { phase = .failed; return }
            let hits = try JSONDecoder().decode([SearchHit].self, from: data)
            threadIds = Set(hits.map(\.threadId))
            phase = .done
        } catch {
            if !Task.isCancelled { phase = .failed }
        }
    }
}

/// EmptyState de la liste quand une recherche est en cours (HomeScreen v2ListEmpty).
struct MobileThreadSearchEmptyState: View {
    let phase: MobileThreadMessageSearch.Phase
    let query: String

    var body: some View {
        let (title, detail): (String, String) = switch phase {
        case .pending, .idle: ("Searching thread messages…", "Looking for \"\(query)\" in messages.")
        case .failed: ("Search failed", "Couldn't search messages for \"\(query)\". Change the search to try again.")
        case .done: ("No results", "No threads matching \"\(query)\".")
        }
        VStack(spacing: 8) {
            Text(title).font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg)
            Text(detail).font(.system(size: 14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .accessibilityElement(children: .combine)
    }
}

/// Menu "Recent searches" de l'en-tête (absent tant que l'historique est vide).
struct MobileRecentSearchesMenu: View {
    let history: MobileThreadSearchHistory
    let onRecall: (String) -> Void
    let onClear: () -> Void

    var body: some View {
        if !history.queries.isEmpty {
            Menu {
                Section("Recent searches") {
                    ForEach(history.queries, id: \.self) { q in
                        Button(q) { onRecall(q) }
                    }
                    Button("Clear search history") { history.clear(); onClear() }
                }
            } label: {
                Image(systemName: "clock").foregroundStyle(T3M.fg)
            }
            .accessibilityLabel("Recent searches")
        }
    }
}
