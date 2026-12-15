#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import FondationKit

// Captures de la résolution de conflits contre un daemon jetable (jamais celui de l'utilisateur).
// Lancée seulement avec FONDATION_PROOF_DAEMON (URL du daemon), FONDATION_PROOF_THREAD et
// FONDATION_PROOF_DIR (dossier des PNG) ; sinon ignorée.

@MainActor
private func render<V: View>(_ view: V, size: CGSize, dark: Bool, to url: URL) async throws {
    let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    window.orderFrontRegardless()
    // Laisse les tâches `.task` lire le daemon et SwiftUI se mettre en page.
    for _ in 0..<40 {
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    try #require(rep.representation(using: .png, properties: [:])).write(to: url)
    window.orderOut(nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["FONDATION_PROOF_DAEMON"] != nil))
@MainActor func captureMergeConflicts() async throws {
    let env = ProcessInfo.processInfo.environment
    let base = try #require(URL(string: env["FONDATION_PROOF_DAEMON"] ?? ""))
    let thread = env["FONDATION_PROOF_THREAD"] ?? "t_demo"
    let dir = URL(fileURLWithPath: env["FONDATION_PROOF_DIR"] ?? NSTemporaryDirectory())
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = FondationStoreViewModel(baseURL: base)
    store.selectedThreadId = thread
    let state = try #require(await store.mergeConflictState(threadId: thread))
    #expect(state.inProgress)
    for dark in [false, true] {
        let suffix = dark ? "dark" : "light"
        try await render(MergeConflictBanner(store: store).frame(width: 520), size: CGSize(width: 520, height: 60), dark: dark,
                         to: dir.appendingPathComponent("01-banner-\(suffix).png"))
        try await render(MergeConflictsView(store: store, threadId: thread), size: CGSize(width: 1000, height: 640), dark: dark,
                         to: dir.appendingPathComponent("02-resolver-\(suffix).png"))
    }
    // Premier fichier tranché (suppression gardée) : la vue ouvre le suivant, avec ses blocs.
    if let first = state.files.first(where: { !$0.resolved && $0.kind != "both-modified" }) {
        _ = await store.resolveMergeConflict(threadId: thread, path: first.path, side: "ours")
    }
    for dark in [false, true] {
        try await render(MergeConflictsView(store: store, threadId: thread), size: CGSize(width: 1100, height: 720), dark: dark,
                         to: dir.appendingPathComponent("03-blocks-\(dark ? "dark" : "light").png"))
    }
}
#endif
