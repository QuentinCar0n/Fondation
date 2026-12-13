import SwiftUI
import FondationKit

/// Ligne T3 « t3 command » (CliCommandSettingsRow), ici pour `fondationd` : Install / Add to PATH / Remove.
/// Installe un lien ~/.local/bin/fondationd vers le binaire de l'app et ajoute ce dossier au PATH dans ~/.zshrc.
struct CliCommandRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var state: CliState?
    @State private var error: String?

    struct CliState: Equatable {
        var installed: Bool
        var onPath: Bool
        var shadowedBy: String?
        var source: String?
    }

    nonisolated static let linkPath = NSHomeDirectory() + "/.local/bin/fondationd"
    nonisolated static let rcPath = NSHomeDirectory() + "/.zshrc"

    var body: some View {
        SRow("fondationd command", detail) {
            HStack(spacing: 8) {
                if let s = state {
                    // Agit sur la machine : crée ou retire le lien et modifie ~/.zshrc.
                    if !s.installed {
                        SButton("Install") { run { try Self.install() } }.disabled(s.source == nil)
                    } else if !s.onPath {
                        SButton("Add to PATH") { run { try Self.addToPath() } }
                    }
                    if s.installed { SButton("Remove") { run { try FileManager.default.removeItem(atPath: Self.linkPath) } } }
                }
            }
        }
        .task { state = await Self.probe() }
    }

    private var detail: String {
        if let error { return error }
        guard let s = state else { return "Run Fondation from a terminal." }
        if s.source == nil { return "The fondationd command is unavailable." }
        if let other = s.shadowedBy { return "Another fondationd at \(other) runs first in a new terminal. Remove it to use Fondation's." }
        if !s.installed { return "Run Fondation from a terminal." }
        return s.onPath ? "Installed at \(Self.linkPath). Open a new terminal to use it." : "Installed at \(Self.linkPath), which is not on your PATH yet."
    }

    private func run(_ f: @escaping () throws -> Void) {
        do { try f(); error = nil } catch { self.error = "Something went wrong." }
        Task { state = await Self.probe() }
    }

    nonisolated static func sourceBinary() -> String? {
        let fm = FileManager.default
        var c = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fondationd").path]
        #if DEBUG
        // Development: a locally built daemon (FONDATION_DEV_DAEMON=<repo>/target/release/fondationd).
        if let dev = ProcessInfo.processInfo.environment["FONDATION_DEV_DAEMON"], !dev.isEmpty { c.append(dev) }
        #endif
        return c.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Lecture de l'état hors du fil principal (système de fichiers et PATH du shell).
    static func probe() async -> CliState {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let installed = (try? fm.destinationOfSymbolicLink(atPath: linkPath)) != nil || fm.isExecutableFile(atPath: linkPath)
            let rc = (try? String(contentsOfFile: rcPath, encoding: .utf8)) ?? ""
            let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
            let onPath = envPath.split(separator: ":").contains { $0 == "\(NSHomeDirectory())/.local/bin" } || rc.contains(".local/bin")
            let shadow = ["/usr/local/bin/fondationd", "/opt/homebrew/bin/fondationd"].first { fm.isExecutableFile(atPath: $0) }
            return CliState(installed: installed, onPath: onPath, shadowedBy: shadow, source: sourceBinary())
        }.value
    }

    static func install() throws {
        guard let src = sourceBinary() else { return }
        let dir = (linkPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: linkPath)
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: src)
        try addToPath()
    }

    static func addToPath() throws {
        let rc = (try? String(contentsOfFile: rcPath, encoding: .utf8)) ?? ""
        guard !rc.contains(".local/bin") else { return }
        let line = "\n# Added by Fondation\nexport PATH=\"$HOME/.local/bin:$PATH\"\n"
        if let h = FileHandle(forWritingAtPath: rcPath) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try h.close()
        } else {
            try line.write(toFile: rcPath, atomically: true, encoding: .utf8)
        }
    }
}
