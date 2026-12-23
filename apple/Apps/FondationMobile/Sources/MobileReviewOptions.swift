import FondationKit
import SwiftUI

// Options of the Changes screen (MobileScreensReview.swift) that the workspace panel's diff had:
// comparison branch, layout, viewed files, git hook approval. The iPhone has one Changes screen.

/// One line of the split layout: the removed line and the added one that replaces it.
struct MobileReviewPair: Identifiable {
    let left: MobileReviewRow?
    let right: MobileReviewRow?
    var id: Int { left?.id ?? right?.id ?? -1 }

    /// Headers stay alone on the left; consecutive removed and added lines are paired in order.
    static func pairs(_ rows: [MobileReviewRow]) -> [MobileReviewPair] {
        var out: [MobileReviewPair] = []
        var dels: [MobileReviewRow] = [], adds: [MobileReviewRow] = []
        func flush() {
            for i in 0..<max(dels.count, adds.count) {
                out.append(.init(left: i < dels.count ? dels[i] : nil, right: i < adds.count ? adds[i] : nil))
            }
            dels = []; adds = []
        }
        for r in rows {
            switch r.line?.kind {
            case "del": if !adds.isEmpty { flush() }; dels.append(r)
            case "add": adds.append(r)
            case nil: flush(); out.append(.init(left: r, right: nil))
            default: flush(); out.append(.init(left: r, right: r))
            }
        }
        flush()
        return out
    }
}

extension MobileScreensReviewScreen {
    @ViewBuilder func half(_ r: MobileReviewRow?) -> some View {
        if let r { rowView(r).frame(maxWidth: .infinity, alignment: .topLeading) }
        else { Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
    }

    private func option(_ title: String, on: Bool, _ pick: @escaping () -> Void) -> some View {
        Button(action: pick) { if on { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }

    /// "Compare with": automatic, then the local and the remote branches.
    var compareMenu: some View {
        Menu("Compare with: \(baseLabel ?? (base == "auto" ? "Automatic" : base))") {
            option("Automatic", on: base == "auto") { base = "auto" }
            let local = store.gitRefs.filter { !$0.isRemote }, remote = store.gitRefs.filter(\.isRemote)
            if !local.isEmpty { Section("Branch") { ForEach(local) { b in option(b.name, on: base == b.name) { base = b.name } } } }
            if !remote.isEmpty { Section("Remote") { ForEach(remote) { b in option(b.name, on: base == b.name) { base = b.name } } } }
        }
    }

    var layoutMenu: some View {
        Menu("Layout") {
            Picker("Layout", selection: $split) {
                Text("Stacked").tag(false)
                Text("Split").tag(true)
            }
            .pickerStyle(.inline)
            Toggle("Wrap lines", isOn: $wrap)
            Toggle("Ignore whitespace", isOn: $ignoreWhitespace)
        }
    }

    var filesMenu: some View {
        Menu("Files") {
            Toggle("Hide test files", isOn: $hideTests)
            Section {
                Button("Expand all files") { collapsed = [] }
                Button("Collapse all files") { collapsed = Set(files.map(\.path)) }
            }
            Section {
                Button("Mark all as viewed") { setViewed(true) }
                Button("Mark all as not viewed") { setViewed(false) }
            }
        }
    }

    private func setViewed(_ on: Bool) {
        for f in files where store.viewedFiles.contains(f.path) != on {
            Task { await store.toggleFileViewed(filePath: f.path) }
        }
    }
}

/// A push stopped on the project's git hooks: the person approves them first.
struct MobileReviewHookApproval: View {
    @Bindable var store: FondationStoreViewModel

    var body: some View {
        if let hook = store.pendingHookApproval {
            VStack(alignment: .leading, spacing: 8) {
                Text("Git hook detected: \(hook.hooks.joined(separator: ", "))").font(.subheadline.weight(.medium)).foregroundStyle(MStyle.fg)
                Text("BLAKE3 \(hook.digest.prefix(16))…").font(.footnote.monospaced()).foregroundStyle(MStyle.muted)
                HStack {
                    Button("Approve and push") { Task { await store.approvePushHooksAndRetry() } }.fAccentProminentButton()
                    Button("Cancel") { store.pendingHookApproval = nil }.buttonStyle(.bordered)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MStyle.groupedCard)
        }
    }
}
