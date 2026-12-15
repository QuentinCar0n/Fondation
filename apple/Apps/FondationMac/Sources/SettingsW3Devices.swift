import AppKit
import FondationKit
import SwiftUI

/// Source de devices `ssh://[user@]host[:port]` : fichier d'identité et test de connexion
/// (T3 « Identity file », « Testing connection », « {host}: connection checks passed »).
/// Le test ouvre une session `ssh` non interactive et vérifie `xcrun simctl` sur l'hôte.
struct SSHDeviceSourceCheck: View {
    let source: String
    @AppStorage private var identity: String
    @State private var testing = false
    @State private var result: (ok: Bool, detail: String)?
    @State private var showError = false

    init(source: String) {
        self.source = source
        _identity = AppStorage(wrappedValue: "", "pref.devices.identity.\(source)")
    }

    struct Target: Equatable { let host: String; let user: String?; let port: String? }

    static func parse(_ s: String) -> Target? {
        guard s.hasPrefix("ssh://"), let u = URLComponents(string: s), let host = u.host, !host.isEmpty else { return nil }
        return Target(host: host, user: u.user, port: u.port.map(String.init))
    }

    static func arguments(_ t: Target, identity: String) -> [String] {
        var a = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new"]
        if !identity.isEmpty { a += ["-i", (identity as NSString).expandingTildeInPath, "-o", "IdentitiesOnly=yes"] }
        if let p = t.port { a += ["-p", p] }
        a.append(t.user.map { "\($0)@\(t.host)" } ?? t.host)
        a += ["--", "xcrun simctl help >/dev/null && echo fondation-ok"]
        return a
    }

    var body: some View {
        if let target = Self.parse(source) {
            HStack(spacing: 6) {
                Button { pickIdentity() } label: {
                    Text(identity.isEmpty ? "Identity file" : (identity as NSString).lastPathComponent)
                        .font(SFont.ui(12)).lineLimit(1)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(identity.isEmpty ? "Identity file" : identity)
                .accessibilityLabel("Identity file")
                if testing {
                    ProgressView().controlSize(.small)
                    Text("Testing connection").font(SFont.ui(12)).foregroundStyle(.secondary)
                } else if let r = result {
                    if r.ok {
                        Text("\(target.host): connection checks passed").font(SFont.ui(12)).foregroundStyle(T3.added)
                    } else {
                        Button("Show error") { showError.toggle() }
                            .buttonStyle(.plain).font(SFont.ui(12)).foregroundStyle(T3.removed)
                            .popover(isPresented: $showError) {
                                Text(r.detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                    .padding(12).frame(maxWidth: 420)
                            }
                    }
                }
                SButton("Test") { Task { await test(target) } }.disabled(testing)
            }
        }
    }

    private func pickIdentity() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: ("~/.ssh" as NSString).expandingTildeInPath)
        if panel.runModal() == .OK, let url = panel.url { identity = url.path; result = nil }
    }

    private func test(_ t: Target) async {
        testing = true
        result = nil
        let args = Self.arguments(t, identity: identity)
        let (status, output) = await Self.run("/usr/bin/ssh", args)
        testing = false
        let ok = status == 0 && output.contains("fondation-ok")
        result = (ok, ok ? "" : (output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "ssh exited with \(status)." : output))
    }

    /// Lance sans shell : l'hôte et le chemin d'identité restent des arguments.
    static func run(_ exe: String, _ args: [String]) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                p.standardInput = FileHandle.nullDevice
                do {
                    try p.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
                } catch {
                    cont.resume(returning: (-1, error.localizedDescription))
                }
            }
        }
    }
}
