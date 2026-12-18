import SwiftUI
import FondationKit

// Area ios-lists: small views shared by the Chats list and its sheets.

/// AcpRegistryFallbackIcon (components/ProviderIcon.tsx): the ACP registry mark T3 draws for registry agents
/// (the replay fake agent included), viewBox 576 x 220 fitted into a size x size box, mono #e5e5e5 / #171717.
struct MobileAcpLogo: View {
    @Environment(\.colorScheme) private var scheme
    var size: CGFloat = 16

    static func matches(_ lowercasedProvider: String) -> Bool {
        lowercasedProvider.contains("acp") || lowercasedProvider.contains("replay")
    }

    private static let path = SVGPathParser.parse("M568.003 115.821 517.278 27.966C507.183 10.482 489.084.023 468.894.023c-20.167 0-38.22 10.413-48.338 27.852L343.251 161.75H242.755c-6.525 0-12.369-3.365-15.62-9.004-3.274-5.639-3.274-12.369 0-18.03l50.726-87.855c3.251-5.639 9.094-9.027 15.62-9.027 6.525 0 12.346 3.365 15.62 9.027l3.024 5.229a6.81 6.81 0 0 0 5.911 3.411c2.433 0 4.707-1.319 5.912-3.433l13.437-23.555c1.41-2.479 1.137-5.571-.682-7.753C325.699 7.57 309.874 0 293.322 0c-.66 0-1.319 0-2.001.045-19.281.705-36.561 11.141-46.247 27.898l-44.859 77.714-44.405-76.509C145.465 11.209 126.594.023 106.608.023c-.659 0-1.319 0-2.001.045-19.28.705-36.56 11.141-46.246 27.898L7.658 115.821c-13.915 24.078-8.526 52.999 13.392 71.938 8.844 7.663 20.554 11.869 32.968 11.869h94.63c2.433 0 4.684-1.296 5.912-3.411l13.96-24.191a6.81 6.81 0 0 0 0-6.821c-1.228-2.115-3.479-3.411-5.912-3.411H56.042c-6.526 0-12.369-3.365-15.62-9.004-3.275-5.638-3.275-12.368 0-18.03l50.725-87.854c3.252-5.639 9.095-9.027 15.62-9.027 6.526 0 12.346 3.365 15.62 9.027l72.439 125.62c.205.364.432.682.705 1 3.229 5.139 7.299 9.959 12.255 14.256 8.845 7.662 20.554 11.869 32.968 11.869h80.67l-5.843 10.118a6.81 6.81 0 0 0 0 6.821c1.228 2.114 3.478 3.41 5.911 3.41h27.944c2.432 0 4.683-1.296 5.911-3.41l9.049-15.689 2.774-4.433.114-.205 85.99-149.334c3.251-5.639 9.095-9.027 15.62-9.027 6.526 0 12.369 3.365 15.62 9.027l50.726 87.855c3.251 5.639 3.274 12.391 0 18.03-3.252 5.639-9.095 9.027-15.62 9.027H418.669c-2.433 0-4.684 1.296-5.912 3.41l-13.983 24.192a6.81 6.81 0 0 0 0 6.821c1.228 2.114 3.479 3.41 5.912 3.41H518.21c21.6 0 41.085-11.436 50.816-29.83 9.027-17.053 8.64-37.22-1.045-54Z")

    var body: some View {
        let s = size / 576
        let h = 220 * s
        Self.path
            .applying(CGAffineTransform(scaleX: s, y: s).concatenating(CGAffineTransform(translationX: 0, y: (size - h) / 2)))
            .fill(scheme == .dark ? T3.hex(0xE5E5E5) : T3.hex(0x171717))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Pull requests linked to threads (`GET /api/thread-links?kind=pr`), the data behind T3's PR chip on
/// thread rows (thread.pull-request-link snapshots). First link per thread wins, like T3's row.
@MainActor
@Observable
final class MobileThreadLinks {
    static let shared = MobileThreadLinks()
    private(set) var pullRequestByThread: [String: UInt64] = [:]

    private struct Link: Decodable {
        let thread_id: String
        let number: UInt64?
    }

    func refresh(baseURL: URL) async {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/thread-links"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "kind", value: "pr")]
        guard let url = comps?.url,
              let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let links = try? JSONDecoder().decode([Link].self, from: data) else { return }
        var out: [String: UInt64] = [:]
        for l in links { if let n = l.number, out[l.thread_id] == nil { out[l.thread_id] = n } }
        if out != pullRequestByThread { pullRequestByThread = out }
    }
}

/// sortHomeProjectScopes (client-runtime homeProjectScopes.ts, projectSortOrder "updated_at"): projects by
/// their latest thread activity, newest first, then by title. Used by Choose project and the project filter.
enum MobileProjectOrder {
    /// Same order as the Mac sidebar's "Last user message" (ThreadListOrder).
    static func byActivity(_ shell: ShellSnapshot?, settled: [ThreadSummary]) -> [Project] {
        // [bots] A bot's project (`prj_bot_<id>`) holds its home thread: never listed with the user's projects.
        ThreadListOrder.projectsByActivity(shell, settled: settled).filter { !$0.isBotProject }
    }
}

/// Debug switches for captures: launch environment or a `defaults write` key of the same name.
enum MobileListsDebug {
    static func flag(_ key: String) -> Bool {
        ProcessInfo.processInfo.environment[key] == "1" || UserDefaults.standard.string(forKey: key) == "1"
    }
}

/// ThreadRouteScreen headerOriginLabel: "Subagent of <parent>" for a delegated task, else "From <origin>"
/// for a thread an agent started through a linked environment ("linked:<env>") or the MCP server.
enum MobileThreadOrigin {
    @MainActor
    static func label(_ t: ThreadSummary?, shell: ShellSnapshot?) -> String? {
        guard let t, let o = t.linkOrigin, !o.isEmpty else { return nil }
        if o.hasPrefix("delegate"), let pid = t.parentThreadId {
            let title = shell?.activeThreads.first { $0.id == pid }?.title
            return title.map { "Subagent of \($0)" }
        }
        if o.hasPrefix("linked:") { let l = String(o.dropFirst(7)); return l.isEmpty ? nil : "From \(l)" }
        if o == "mcp_launch" { return "From MCP" }
        return nil
    }
}

extension View {
    /// iOS 26 scroll edge "pocket" under the navigation bar: T3's list has a flat bar, and hiding the effect
    /// spares UIKit the per-frame pocket update while scrolling.
    @ViewBuilder
    func mobileTopEdgeEffectHidden() -> some View {
        if #available(iOS 26.0, *) { self.scrollEdgeEffectHidden(true, for: .top) } else { self }
    }

    /// En-tête transparent des racines d'onglet (Threads, PRs, Usage, Settings) : pas de bande pleine,
    /// le contenu passe sous le titre et les boutons avec l'effet de bord de défilement doux d'iOS 26
    /// (flou et fondu). Avant iOS 26, barre pleine couleur écran.
    @ViewBuilder
    func mobileTransparentHeader() -> some View {
        if #available(iOS 26.0, *) {
            self.toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self.toolbarBackground(T3M.screen, for: .navigationBar)
        }
    }
}
