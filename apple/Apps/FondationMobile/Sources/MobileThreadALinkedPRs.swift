import FondationKit
import SwiftUI
import UIKit

// [ios-threads A] Section "Linked pull requests" de la feuille Git du fil, copiée apps/mobile
// GitOverviewSheet.tsx (416-530) et LinkedPullRequestList.tsx : une ligne par PR liée (dépôt, #numéro,
// vérifications, +/-, titre ; "Waiting for host state" tant que la forge n'a rien rendu), libellé
// VoiceOver complet ("Pull request 12, …, conflicts with main, checks failing"), indice "Touch and hold
// for actions." et menu ; appui = ouvrir la PR, échec = "Unable to open PR". Puis la ligne
// "Link pull request" / "Attach a pull request by URL or number".
// Données : MobileScreensThreadPRModel (liens /api/thread-links + PR de la branche du fil).

struct MobileThreadALinkedPRSection: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    var onClose: () -> Void = {}
    @State private var model = MobileScreensThreadPRModel()
    @State private var linking = false
    @State private var linkInput = ""
    @State private var linkError: String?
    @State private var openFailed = false

    var body: some View {
        Section("Linked pull requests") {
            ForEach(model.lines) { line in
                MobileThreadALinkedPRRow(line: line, open: { open(line) }, copy: {
                    MobileCopy.copy(line.pr?.url ?? line.url)
                })
            }
            Button { linkInput = ""; linkError = nil; linking = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "link").font(.scaled(17)).foregroundStyle(MStyle.fg).frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Link pull request").foregroundStyle(MStyle.fg)
                        Text("Attach a pull request by URL or number").font(.scaled(13)).foregroundStyle(MStyle.muted)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
        .task { await model.load(store: store, threadId: threadId) }
        .alert("Link pull request", isPresented: $linking) {
            TextField("#123 or https://github.com/owner/repo/pull/123", text: $linkInput)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Link") {
                Task { if let e = await model.link(store: store, threadId: threadId, raw: linkInput) { linkError = e; linking = true } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(linkError ?? "Enter a pull request number or URL.")
        }
        .alert("Unable to open PR", isPresented: $openFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("The pull request could not be opened.") }
    }

    /// `openPullRequest` : la PR s'ouvre si la forge la connaît, sinon alerte.
    private func open(_ line: MobileScreensThreadPRModel.Line) {
        guard line.pr != nil else {
            openFailed = true
            return
        }
        let pid = store.shell?.activeThreads.first { $0.id == threadId }?.projectId
        onClose()
        NotificationCenter.default.post(name: .mobileOpenThreadPR, object: nil,
                                        userInfo: ["number": line.number, "projectId": pid as Any])
    }
}

struct MobileThreadALinkedPRRow: View {
    let line: MobileScreensThreadPRModel.Line
    let open: () -> Void
    let copy: () -> Void

    private var pr: MobilePullRequest? { line.pr }
    private var isOpen: Bool { pr == nil || pr?.state == "open" }

    static func statusLabel(_ pr: MobilePullRequest) -> String {
        if pr.state == "merged" { return "Merged" }
        if pr.state == "closed" { return "Closed" }
        return pr.isDraft ? "Draft" : "Open"
    }

    private var repository: String {
        if let r = pr?.repository, !r.isEmpty { return r }
        let parts = line.url.split(separator: "/")
        if let i = parts.firstIndex(of: "pull"), i >= 2 { return "\(parts[i - 2])/\(parts[i - 1])" }
        return ""
    }

    /// Libellé VoiceOver de LinkedPullRequestList.tsx (96-122).
    var accessibilityText: String {
        var parts = ["Pull request \(line.number), \(pr?.title ?? "waiting for host state")"]
        if let pr {
            parts.append(Self.statusLabel(pr))
            if pr.mergeability == "conflicting" || pr.mergeability == "CONFLICTING" {
                parts.append(pr.baseBranch.isEmpty ? "has conflicts" : "conflicts with \(pr.baseBranch)")
            }
        }
        if !repository.isEmpty { parts.append(repository) }
        if isOpen, let c = pr?.checksState {
            parts.append(c == "passing" ? "checks passing" : c == "failing" ? "checks failing" : "checks pending")
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon).font(.scaled(18)).foregroundStyle(tint).frame(width: 24).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if !repository.isEmpty {
                            Text(repository).font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(1)
                        }
                        Text("#\(line.number)").font(.scaled(12)).foregroundStyle(MStyle.muted)
                        Spacer(minLength: 4)
                        if isOpen, let c = pr?.checksState {
                            Image(systemName: c == "passing" ? "checkmark.circle" : c == "failing" ? "xmark.circle" : "clock")
                                .font(.scaled(12))
                                .foregroundStyle(c == "passing" ? MStyle.emerald : c == "failing" ? MStyle.danger : MStyle.muted)
                        }
                        if let pr, pr.additions + pr.deletions > 0 {
                            Text("+\(pr.additions)").font(.scaled(11)).monospacedDigit().foregroundStyle(MStyle.emerald)
                            Text("−\(pr.deletions)").font(.scaled(11)).monospacedDigit().foregroundStyle(MStyle.danger)
                        }
                    }
                    Text(pr?.title ?? "Waiting for host state")
                        .font(.scaled(16, weight: .medium)).foregroundStyle(MStyle.fg).lineLimit(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Touch and hold for actions.")
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            Button { open() } label: { Label("Open pull request", systemImage: "arrow.up.right.square") }
            Button { copy() } label: { Label("Copy link", systemImage: "link") }
        } preview: {
            Text("#\(line.number) · \(repository)").padding()
        }
    }

    private var icon: String {
        guard let pr else { return "arrow.triangle.pull" }
        switch pr.state {
        case "merged": return "arrow.triangle.merge"
        case "closed": return "xmark.circle"
        default: return "arrow.triangle.pull"
        }
    }
    private var tint: Color {
        guard let pr else { return MStyle.muted }
        switch pr.state {
        case "merged": return .purple
        case "closed": return .red
        default: return pr.isDraft ? MStyle.muted : MStyle.emerald
        }
    }
}
