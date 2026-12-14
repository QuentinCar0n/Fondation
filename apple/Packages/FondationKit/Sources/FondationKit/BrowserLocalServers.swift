import Foundation
#if os(macOS)
import AppKit
#endif

/// Serveur HTTP local en écoute (liste "Local servers" de l'état vide du Browser T3, bloc "Servers" de la carte).
public struct LocalServer: Identifiable, Hashable, Sendable {
    public let name: String
    public let port: Int
    public var pid: Int32 = 0
    /// "configured" (URL de preview d'un script de projet) ou "scanner" (processus lancé par un terminal ou un agent).
    public var source: String = "scanner"
    public var id: Int { port }
    public var url: String { "http://localhost:" + String(port) }
    public var label: String { name + " localhost:" + String(port) }
    public init(name: String, port: Int, pid: Int32 = 0, source: String = "scanner") {
        self.name = name; self.port = port; self.pid = pid; self.source = source
    }
}

/// Règle T3 (PortDiscovery, runtimeLayer) : un port n'est listé que s'il appartient à un processus lancé
/// par un terminal ou un agent du serveur (`isOwned`), ou s'il correspond à une URL de preview configurée
/// qui répond en HTML (2xx hors 204/205 avec `text/html` / `application/xhtml+xml`, ou redirection 301-308).
/// Ici le "serveur" est le démon fondationd : on garde les écouteurs dont un ancêtre est le démon.
public enum LocalServerScanner {
    struct Listener: Equatable { let pid: Int32; let command: String; let host: String; let port: Int }

    public static func scan(daemonPort: Int? = nil, configuredURLs: [String] = []) async -> [LocalServer] {
        #if os(macOS)
        let dport = daemonPort ?? defaultDaemonPort()
        let own = ProcessInfo.processInfo.processIdentifier
        let (listeners, parents) = await Task.detached(priority: .utility) { () -> ([Listener], [Int32: Int32]) in
            (parseListeners(run("/usr/sbin/lsof", ["+c", "0", "-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcn"])),
             parseParents(run("/bin/ps", ["-axo", "pid=,ppid="])))
        }.value
        let owners = Set(listeners.filter { $0.port == dport }.map(\.pid))
        let owned = ownedServers(listeners, parents: parents, owners: owners, ownPid: own)
        let configured = await probeConfigured(configuredURLs)
        return merge(configured: configured, owned: owned)
        #else
        return []
        #endif
    }

    static func defaultDaemonPort() -> Int {
        if let s = ProcessInfo.processInfo.environment["FONDATION_DAEMON_URL"], let p = URL(string: s)?.port { return p }
        return 7433
    }

    static func run(_ path: String, _ args: [String]) -> String {
        #if !os(macOS)
        return ""
        #else
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
        #endif
    }

    /// Sortie `lsof -F pcn` : lignes `p<pid>`, `c<commande>`, `n<adresse:port>`.
    static func parseListeners(_ out: String) -> [Listener] {
        var pid: Int32 = 0, cmd = ""
        var result: [Listener] = []
        for line in out.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let v = String(line.dropFirst())
            switch tag {
            case "p": pid = Int32(v) ?? 0
            case "c": cmd = v
            case "n":
                guard let colon = v.lastIndex(of: ":"), let port = Int(v[v.index(after: colon)...]) else { continue }
                result.append(Listener(pid: pid, command: cmd, host: String(v[..<colon]), port: port))
            default: break
            }
        }
        return result
    }

    static func parseParents(_ out: String) -> [Int32: Int32] {
        var m: [Int32: Int32] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            if f.count >= 2, let a = Int32(f[0]), let b = Int32(f[1]) { m[a] = b }
        }
        return m
    }

    static func isPreviewBrowser(_ command: String) -> Bool {
        let c = command.lowercased()
        return ["chrome", "chromium", "msedge", "microsoft edge", "brave"].contains { c.contains($0) }
    }

    static let loopbackHosts: Set<String> = ["127.0.0.1", "*", "[::1]", "localhost", "[::]", "0.0.0.0"]

    /// Écouteurs en boucle locale dont un ancêtre (strict) est l'un des `owners` (le démon).
    static func ownedServers(_ ls: [Listener], parents: [Int32: Int32], owners: Set<Int32>, ownPid: Int32) -> [LocalServer] {
        var seen = Set<Int>()
        var out: [LocalServer] = []
        for l in ls where l.pid != ownPid && !owners.contains(l.pid) && loopbackHosts.contains(l.host) {
            // The daemon's own headless preview browser (DevTools port) is not a project server.
            if let p = parents[l.pid], owners.contains(p), isPreviewBrowser(l.command) { continue }
            var cur = parents[l.pid]
            var depth = 0
            var isOwned = false
            while let c = cur, c > 1, depth < 64 {
                if owners.contains(c) { isOwned = true; break }
                cur = parents[c]; depth += 1
            }
            guard isOwned, seen.insert(l.port).inserted else { continue }
            out.append(LocalServer(name: displayName(pid: l.pid, command: l.command), port: l.port, pid: l.pid))
        }
        return out
    }

    /// URLs de preview configurées : gardées si elles répondent comme une page web (règle `probeWebUrl` de T3).
    static func probeConfigured(_ urls: [String]) async -> [LocalServer] {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.5
        let delegate = NoRedirect()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        var candidates: [(URL, Int)] = []
        for raw in urls {
            guard let u = URL(string: raw), let scheme = u.scheme, ["http", "https"].contains(scheme),
                  let host = u.host, ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) else { continue }
            candidates.append((u, u.port ?? (scheme == "http" ? 80 : 443)))
        }
        return await withTaskGroup(of: LocalServer?.self) { group -> [LocalServer] in
            for (u, port) in candidates {
                group.addTask {
                    guard let (_, resp) = try? await session.data(from: u), let http = resp as? HTTPURLResponse else { return nil }
                    return isWebResponse(status: http.statusCode, contentType: http.value(forHTTPHeaderField: "Content-Type"),
                                         location: http.value(forHTTPHeaderField: "Location"))
                        ? LocalServer(name: u.host ?? "localhost", port: port, source: "configured") : nil
                }
            }
            var out: [LocalServer] = []
            for await r in group { if let r { out.append(r) } }
            return out
        }
    }

    static func isWebResponse(status: Int, contentType: String?, location: String?) -> Bool {
        if [301, 302, 303, 307, 308].contains(status), let l = location?.trimmingCharacters(in: .whitespaces), !l.isEmpty { return true }
        guard (200..<300).contains(status), status != 204, status != 205 else { return false }
        let ct = contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        return ct == "text/html" || ct == "application/xhtml+xml"
    }

    /// Tri T3 : configurées d'abord, puis par port ; un port configuré déjà découvert garde son nom de processus.
    static func merge(configured: [LocalServer], owned: [LocalServer]) -> [LocalServer] {
        var byPort: [Int: LocalServer] = [:]
        for s in owned { byPort[s.port] = s }
        for c in configured {
            if let o = byPort[c.port] { var m = o; m.source = "configured"; byPort[c.port] = m } else { byPort[c.port] = c }
        }
        return byPort.values.sorted { a, b in
            a.source == b.source ? a.port < b.port : a.source == "configured"
        }
    }

    static func displayName(pid: Int32, command: String) -> String {
        #if os(macOS)
        if let n = NSRunningApplication(processIdentifier: pid)?.localizedName, !n.isEmpty { return n }
        #endif
        let c = command.replacingOccurrences(of: "\\x20", with: " ")
        if c.lowercased().hasPrefix("python") { return "Python" }
        if c == "node" { return "Node.js" }
        return c
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
