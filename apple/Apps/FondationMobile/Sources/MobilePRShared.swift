import SwiftUI
import FondationKit
import AVKit

// [ios-pr] Briques communes des écrans PR iOS (pullRequestStatus.ts, PullRequestPresentation.tsx,
// PullRequestControls.tsx PullRequestCardRow / CardGroup).

enum MobilePR {
    static var violet: Color { MStyle.adaptive(light: 0x7F22FE, dark: 0xA684FF) } // adaptive-violet-600-400
    static var emerald: Color { MStyle.adaptive(light: 0x009966, dark: 0x00D492) } // adaptive-emerald-600-400
    static var subtle: Color { MStyle.overlay.opacity(0.06) }
    static var subtleStrong: Color { MStyle.overlay.opacity(0.1) }
    static var selected: Color { MStyle.primarySoft }

    struct Status { let label: String; let icon: String; let tint: Color; let custom: Bool }

    /// `pullRequestStatus` : Open / Merged / Closed / Draft.
    static func status(state: String, isDraft: Bool) -> Status {
        if isDraft && state == "open" { return Status(label: "Draft", icon: "draft", tint: MStyle.muted, custom: true) }
        switch state {
        case "merged": return Status(label: "Merged", icon: "arrow.triangle.merge", tint: violet, custom: false)
        case "closed": return Status(label: "Closed", icon: "closed", tint: MStyle.danger, custom: true)
        default: return Status(label: "Open", icon: "arrow.triangle.pull", tint: emerald, custom: false)
        }
    }

    /// `pullRequestChecksStatus` (icône de ligne de liste).
    static func checks(_ state: String?) -> (icon: String, tint: Color, label: String, spoken: String)? {
        switch state {
        case "passing": ("checkmark.circle", emerald, "Checks passing", "checks passing")
        case "failing": ("exclamationmark.circle", MStyle.danger, "Checks failing", "checks failing")
        case "pending": ("clock", MStyle.warning, "Checks pending", "checks pending")
        default: nil
        }
    }

    /// `pullRequestListReviewStatus`.
    static func review(decision: String?, requested: Bool) -> (icon: String, tint: Color, label: String)? {
        if requested { return ("eye", MStyle.warning, "Review requested") }
        switch decision {
        case "approved": return ("checkmark", emerald, "Approved")
        case "changes-requested": return ("plusminus", MStyle.danger, "Changes requested")
        case "review-required": return ("bubble.left", MStyle.muted, "Review required")
        default: return nil
        }
    }

    /// `checkStatus` d'un check du détail.
    static func check(_ status: String) -> (label: String, icon: String, tint: Color) {
        switch status {
        case "success": ("Passed", "checkmark.circle", emerald)
        case "failure": ("Failed", "exclamationmark.circle", MStyle.danger)
        case "action-required": ("Action required", "exclamationmark.circle", MStyle.warning)
        case "pending": ("Pending", "clock", MStyle.warning)
        case "cancelled": ("Cancelled", "minus", MStyle.muted)
        case "skipped": ("Skipped", "slash.circle", MStyle.muted)
        default: ("Neutral", "minus", MStyle.muted)
        }
    }

    static let checkPriority = ["failure": 0, "action-required": 1, "pending": 2, "cancelled": 3, "neutral": 4, "skipped": 5, "success": 6]

    /// `pullRequestChecksSummary`.
    static func checksSummary(_ checks: [MobilePRCheck]) -> (label: String, title: String, count: String?, icon: String, tint: Color) {
        let failed = checks.filter { $0.status == "failure" || $0.status == "cancelled" }.count
        let required = checks.filter { $0.status == "action-required" }.count
        let pending = checks.filter { $0.status == "pending" }.count
        let passed = checks.filter { $0.status == "success" }.count
        let total = checks.count
        let count = total > 0 ? "\(passed) of \(total)" : nil
        if failed > 0 {
            let l = failed == 1 ? "1 check failing" : "\(failed) checks failing"
            return (l, l, count, "exclamationmark.circle", MStyle.danger)
        }
        if required > 0 {
            return (required == 1 ? "1 needs attention" : "\(required) need attention", "Checks need attention", "\(required) awaiting action", "exclamationmark.circle", MStyle.warning)
        }
        if pending > 0 { return ("\(pending) pending", "Checks running", "\(pending) pending", "clock", MStyle.warning) }
        if passed > 0 { return ("\(passed) of \(total) passed", passed == total ? "All checks passed" : "Checks completed", count, "checkmark.circle", emerald) }
        return (total > 0 ? "\(total) completed" : "No checks reported", total > 0 ? "Checks completed" : "No checks reported", count, "minus", MStyle.muted)
    }

    static func labelColor(_ hex: String?) -> Color? {
        guard let hex, hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
        return FStyle.hex(v)
    }

    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }()
    nonisolated(unsafe) private static let isoFrac: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()

    static func date(_ s: String) -> Date? { iso.date(from: s) ?? isoFrac.date(from: s) }

    /// `relativeTime` compact : <1m, 5m, 3h, 2d.
    static func relative(_ s: String, now: Date = Date()) -> String {
        guard let d = date(s) else { return "" }
        let m = Int(now.timeIntervalSince(d) / 60)
        if m < 1 { return "<1m" }
        if m < 60 { return "\(m)m" }
        let h = m / 60
        if h < 24 { return "\(h)h" }
        let days = h / 24
        if days < 30 { return "\(days)d" }
        if days < 365 { return "\(days / 30)mo" }
        return "\(days / 365)y"
    }
}

/// Glyphe de statut : SF Symbol, ou le dessin pour Draft / Closed.
struct MobilePRGlyph: View {
    let status: MobilePR.Status
    var size: CGFloat = 20
    var body: some View {
        if status.custom {
            ZStack {
                FIcon(name: .gitPullRequest, size: size, color: status.tint, strokeScale: 0.9)
                if status.icon == "closed" {
                    Image(systemName: "xmark").font(.scaled(size * 0.32, weight: .bold)).foregroundStyle(status.tint)
                        .offset(x: size * 0.3, y: -size * 0.28)
                }
            }
            .frame(width: size, height: size)
        } else {
            Image(systemName: status.icon).font(.scaled(size * 0.8)).foregroundStyle(status.tint).frame(width: size, height: size)
        }
    }
}

/// `PullRequestAvatar` : initiale sur pastille (pas d'image réseau sur la forge locale).
struct MobilePRAvatar: View {
    let login: String?
    var size: CGFloat = 16
    var body: some View {
        Circle().fill(MobilePR.subtleStrong)
            .overlay(Text(String((login ?? "?").prefix(1)).uppercased()).font(.scaled(size * 0.55, weight: .semibold)).foregroundStyle(MStyle.muted))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// `PullRequestDiffStats compact`.
struct MobilePRDiffStats: View {
    let additions: UInt32
    let deletions: UInt32
    var body: some View {
        HStack(spacing: 4) {
            Text("+\(additions)").foregroundStyle(MobilePR.emerald)
            Text("-\(deletions)").foregroundStyle(MStyle.danger)
        }
        .font(.scaled(11, weight: .medium).monospacedDigit())
        .accessibilityLabel("\(additions) additions, \(deletions) deletions")
    }
}

/// Pastille de libellé teintée (`ListRowLabel`).
struct MobilePRLabelPill: View {
    let label: MobilePRLabel
    var large = false
    var body: some View {
        let color = MobilePR.labelColor(label.color)
        HStack(spacing: large ? 6 : 4) {
            if let color { Circle().fill(color).frame(width: large ? 6 : 5, height: large ? 6 : 5) }
            Text(label.name).font(.scaled(large ? 13 : 11, weight: large ? .regular : .medium)).foregroundStyle(MStyle.muted).lineLimit(1)
        }
        .padding(.horizontal, large ? 12 : 6).padding(.vertical, large ? 4 : 2)
        .background((color?.opacity(0.125) ?? (large ? MStyle.groupedCard : MobilePR.subtle)), in: RoundedRectangle(cornerRadius: large ? 16 : 6))
        .frame(maxWidth: large ? .infinity : 160, alignment: .leading)
        .fixedSize(horizontal: !large, vertical: false)
    }
}

/// `PullRequestCardGroup` : carte arrondie groupant des `PullRequestCardRow`.
struct MobilePRCardGroup<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}

/// `PullRequestCardRow`.
struct MobilePRCardRow<Trailing: View>: View {
    let title: String
    let icon: String
    var tint: Color = MStyle.muted
    var value: String? = nil
    var detail: String? = nil
    var compact = false
    var expanded: Bool? = nil
    var menu = false
    var destructive = false
    var accessibility: String? = nil
    var onPress: (() -> Void)? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let row = HStack(spacing: 12) {
            Image(systemName: icon).font(.scaled(16)).foregroundStyle(destructive ? MStyle.danger : tint).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.scaled(15, weight: .medium)).foregroundStyle(destructive ? MStyle.danger : MStyle.fg).lineLimit(2)
                if let detail { Text(detail).font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
            if let value { Text(value).font(.scaled(13)).foregroundStyle(MStyle.muted).lineLimit(1) }
            if let expanded {
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.scaled(11, weight: .semibold)).foregroundStyle(MStyle.muted)
            } else if menu {
                Image(systemName: "chevron.up.chevron.down").font(.scaled(11, weight: .semibold)).foregroundStyle(MStyle.muted)
            } else if onPress != nil {
                Image(systemName: "chevron.right").font(.scaled(12, weight: .semibold)).foregroundStyle(MStyle.chevron)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, compact ? 10 : 12)
        .frame(minHeight: compact ? 44 : 52)
        .contentShape(Rectangle())
        if let onPress {
            Button(action: onPress) { row }.buttonStyle(MobileRowPressStyle())
                .accessibilityLabel(accessibility ?? [title, value].compactMap { $0 }.joined(separator: ", "))
        } else {
            row.accessibilityElement(children: .combine).accessibilityLabel(accessibility ?? [title, value].compactMap { $0 }.joined(separator: ", "))
        }
    }
}

extension MobilePRCardRow where Trailing == EmptyView {
    init(title: String, icon: String, tint: Color = MStyle.muted, value: String? = nil, detail: String? = nil, compact: Bool = false,
         expanded: Bool? = nil, menu: Bool = false, destructive: Bool = false, accessibility: String? = nil, onPress: (() -> Void)? = nil) {
        self.init(title: title, icon: icon, tint: tint, value: value, detail: detail, compact: compact, expanded: expanded, menu: menu,
                  destructive: destructive, accessibility: accessibility, onPress: onPress) { EmptyView() }
    }
}

/// Barre grise de chargement (`bg-subtle-strong`).
struct MobilePRSkeleton: View {
    var width: CGFloat? = nil
    var height: CGFloat = 12
    var body: some View {
        RoundedRectangle(cornerRadius: 4).fill(MobilePR.subtleStrong).frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }
}

/// Erreur d'écriture renvoyée par le démon (fausse forge : « write refused »), au format des alertes.
struct MobilePRAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

extension View {
    func mobilePRAlert(_ alert: Binding<MobilePRAlert?>) -> some View {
        self.alert(alert.wrappedValue?.title ?? "", isPresented: Binding(get: { alert.wrappedValue != nil }, set: { if !$0 { alert.wrappedValue = nil } })) {
            Button("OK", role: .cancel) { alert.wrappedValue = nil }
        } message: { Text(alert.wrappedValue?.message ?? "") }
    }
}

/// Message d'une erreur `gh` lisible (« fake gh: write refused … » devient la phrase si besoin).
func mobilePRErrorText(_ error: Error, fallback: String = "Try again.") -> String {
    let raw = (error as? ActivityAPIError)?.message ?? FondationErrorText.describe(error)
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? fallback : trimmed
}

// MARK: - Pièces jointes de la description (PullRequestDescription « Attachments », PullRequestMedia)

struct MobilePRAttachment: Identifiable, Equatable {
    var id: String { url }
    let url: String
    let caption: String
    /// image | video | unknown
    let kind: String

    private static func isWeb(_ u: String) -> Bool { u.hasPrefix("https://") || u.hasPrefix("http://") }
    /// Badges de bots (shields.io, codecov…) : the app les retire (isBotBadgeImage).
    private static func isBadge(_ u: String) -> Bool { ["shields.io", "badge", "codecov.io"].contains { u.contains($0) } }
    static func fileName(_ u: String) -> String {
        let path = u.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? u
        guard let last = path.split(separator: "/").last.map(String.init), last.contains(".") else { return "" }
        return last.removingPercentEncoding ?? last
    }
    private static func kindOf(_ u: String) -> String {
        let n = fileName(u).lowercased()
        if [".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic"].contains(where: n.hasSuffix) { return "image" }
        if [".mp4", ".mov", ".webm", ".m4v"].contains(where: n.hasSuffix) { return "video" }
        return "unknown"
    }

    /// `pullRequestDescriptionContent` : images Markdown et HTML, vidéos, liens de pièces jointes seuls sur leur ligne.
    static func parse(_ markdown: String) -> [MobilePRAttachment] {
        var out: [MobilePRAttachment] = []
        func add(_ url: String, _ caption: String, _ kind: String) {
            guard isWeb(url), !isBadge(url), !out.contains(where: { $0.url == url }) else { return }
            out.append(MobilePRAttachment(url: url, caption: caption, kind: kind))
        }
        let ns = markdown as NSString
        func matches(_ pattern: String) -> [[String]] {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
            return re.matches(in: markdown, range: NSRange(location: 0, length: ns.length)).map { m in
                (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            }
        }
        for m in matches(#"!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+"([^"]*)")?\s*\)"#) {
            add(m[2], m[1].isEmpty ? (m[3].isEmpty ? "Image" : m[3]) : m[1], "image")
        }
        for m in matches(#"<img\b[^>]*?src\s*=\s*"([^"]+)"[^>]*>"#) {
            let alt = matches(#"alt\s*=\s*"([^"]*)""#).first { m[0].contains($0[0]) }?[1] ?? ""
            add(m[1], alt.isEmpty ? "Image" : alt, "image")
        }
        for m in matches(#"<video\b[^>]*?src\s*=\s*"([^"]+)"[^>]*>"#) {
            let name = fileName(m[1]); add(m[1], name.isEmpty ? "Video" : name, "video")
        }
        for line in markdown.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard isWeb(t), !t.contains(" "), t.contains("/user-attachments/") || t.contains("/assets/") else { continue }
            let kind = kindOf(t), name = fileName(t)
            add(t, name.isEmpty ? (kind == "video" ? "Video" : kind == "image" ? "Image" : "Attachment") : name, kind)
        }
        return out
    }
}

/// Tuile 176 pt de la rangée « Attachments » (PullRequestImageAttachment / VideoAttachmentTile / lien).
struct MobilePRAttachmentTile: View {
    let attachment: MobilePRAttachment
    let gallery: [MobilePRAttachment]
    @State private var preview: MobilePRAttachment?

    var body: some View {
        switch attachment.kind {
        case "unknown":
            Button { if let u = URL(string: attachment.url) { UIApplication.shared.open(u) } } label: {
                Text(attachment.caption).font(.scaled(15)).foregroundStyle(MStyle.primary).lineLimit(1)
            }
            .accessibilityAddTraits(.isLink)
        default:
            Button { preview = attachment } label: {
                VStack(alignment: .leading, spacing: 8) {
                    ZStack {
                        AsyncImage(url: attachment.kind == "image" ? URL(string: attachment.url) : nil) { phase in
                            if let img = phase.image { img.resizable().scaledToFit() }
                            else if attachment.kind == "video" { Image(systemName: "play.circle.fill").font(.scaled(34)).foregroundStyle(MStyle.fg) }
                            else { Color.clear }
                        }
                    }
                    .frame(width: 174, height: 112)
                    .background(MStyle.groupedCard)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MStyle.borderSubtle, lineWidth: 1))
                    Text(attachment.caption).font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(1)
                }
                .frame(width: 176, alignment: .leading)
            }
            .buttonStyle(MobileRowPressStyle())
            .accessibilityLabel("View attachment: \(attachment.caption)")
            .accessibilityAddTraits(.isImage)
            .fullScreenCover(item: $preview) { item in MobilePRMediaPreview(start: item, gallery: attachment.kind == "image" ? gallery : [attachment]) }
        }
    }
}

/// Aperçu plein écran (FilePreviewModal / VideoPreviewModal), galerie des images de la description.
struct MobilePRMediaPreview: View {
    let start: MobilePRAttachment
    let gallery: [MobilePRAttachment]
    @Environment(\.dismiss) private var dismiss
    @State private var current: String = ""

    var body: some View {
        NavigationStack {
            TabView(selection: $current) {
                ForEach(gallery) { item in
                    Group {
                        if item.kind == "video", let u = URL(string: item.url) {
                            MobilePRVideo(url: u)
                        } else {
                            AsyncImage(url: URL(string: item.url)) { phase in
                                if let img = phase.image { img.resizable().scaledToFit() }
                                else if phase.error != nil { Text("Image unavailable").foregroundStyle(MStyle.muted) }
                                else { ProgressView() }
                            }
                        }
                    }
                    .tag(item.url)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: gallery.count > 1 ? .automatic : .never))
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(gallery.first { $0.url == current }?.caption ?? start.caption)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close preview") }
                if let u = URL(string: current.isEmpty ? start.url : current) {
                    ToolbarItem(placement: .topBarTrailing) { ShareLink(item: u) { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("Save or share") }
                }
            }
            .onAppear { current = start.url }
        }
    }
}

struct MobilePRVideo: View {
    let url: URL
    @State private var player: AVPlayer?
    var body: some View {
        VideoPlayer(player: player).onAppear { player = AVPlayer(url: url) }.onDisappear { player?.pause() }
    }
}

// MARK: - Routage des PR (connection/PullRequestRoutingSettings.tsx), réglage de cet appareil

enum MobilePRRouting {
    static let options: [(value: String, label: String, description: String)] = [
        ("off", "Off", "Keep source control requests on this environment."),
        ("read", "Read PRs", "Share PR data with other enabled environments."),
        ("read-write", "Read and act", "Actions may use broader source control permissions than the original environment."),
    ]
    private static let key = "fondation.mobile.prRouting"
    static func load() -> [String: String] { (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:] }
    /// Faux si l'appareil n'a pas gardé le choix (relu après écriture).
    static func save(_ map: [String: String]) -> Bool {
        UserDefaults.standard.set(map, forKey: key)
        return (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) == map
    }
}

struct MobilePRRoutingSettings: View {
    let environments: [MobileSavedEnvironment]
    @State private var permissions = MobilePRRouting.load()
    @State private var expanded: String?
    @State private var saving = false
    @State private var alert: MobilePRAlert?

    var body: some View {
        if !environments.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Pull request routing").font(MSType.footnoteMedium).foregroundStyle(MStyle.muted).padding(.horizontal, 7)
                VStack(spacing: 0) {
                    ForEach(environments) { env in
                        let selected = permissions[env.id] ?? "off"
                        Button { withAnimation(MobileMotion.snappy) { expanded = expanded == env.id ? nil : env.id } } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(env.label).font(.scaled(16, weight: .medium)).foregroundStyle(MStyle.fg)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Text(MobilePRRouting.options.first { $0.value == selected }?.label ?? "").font(.scaled(15)).foregroundStyle(MStyle.muted)
                                Image(systemName: expanded == env.id ? "chevron.up" : "chevron.down").font(.scaled(12, weight: .semibold)).foregroundStyle(MStyle.muted)
                            }
                            .padding(16).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(env.label) pull request routing")
                        .accessibilityValue(expanded == env.id ? "Expanded" : "Collapsed")
                        if expanded == env.id {
                            ForEach(MobilePRRouting.options, id: \.value) { o in
                                Button { choose(env.id, o.value) } label: {
                                    HStack(alignment: .top, spacing: 12) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(o.label).font(.scaled(16)).foregroundStyle(MStyle.fg)
                                            Text(o.description).font(.scaled(13)).foregroundStyle(MStyle.muted).fixedSize(horizontal: false, vertical: true)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        if selected == o.value { Image(systemName: "checkmark").foregroundStyle(MStyle.primary) }
                                    }
                                    .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(saving)
                                .accessibilityAddTraits(selected == o.value ? .isSelected : [])
                            }
                        }
                    }
                }
                .background(MStyle.groupedCard).clipShape(RoundedRectangle(cornerRadius: MSRadius.card, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                Text("Trusted environments share PR data and source control access. This device only.")
                    .font(.scaled(13)).foregroundStyle(MStyle.tertiary).padding(.horizontal, 7)
            }
            .mobilePRAlert($alert)
        }
    }

    private func choose(_ id: String, _ value: String) {
        saving = true
        var next = permissions
        next[id] = value
        if MobilePRRouting.save(next) { permissions = next }
        else { alert = MobilePRAlert(title: "Could not save pull request routing permission", message: "Try again before leaving this screen.") }
        saving = false
    }
}

// MARK: - Chargement des listes forge (PR, issues)

/// Lignes grises à la place d'un spinner plein écran, le temps de la première réponse.
struct MobileListSkeletonRows: View {
    var count = 6
    var a11y = "Loading"
    /// Armed while the skeleton shows: the rows that replace it crossfade in place (MobileSkeletonReveal).
    var gate: MobileRevealGate? = nil
    var body: some View {
        ForEach(0..<count, id: \.self) { i in
            MobileListSkeletonRow(index: i)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
                .listRowBackground(MStyle.screen)
                .listRowSeparatorTint(MStyle.borderSubtle)
                .accessibilityHidden(i > 0)
                .accessibilityLabel(a11y)
                .onAppear { if i == 0 { gate?.skeletonShown() } }
        }
    }
}

/// One skeleton row with the geometry of a real forge row (MobilePRListRow, MobileIssueRow): the
/// glyph, a meta line, the title, the labels line, so the real row takes its place without a jump.
struct MobileListSkeletonRow: View {
    var index = 0
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(MobilePR.subtleStrong).frame(width: 16, height: 16).padding(.top, 12)
            VStack(alignment: .leading, spacing: 4) {
                MobilePRSkeleton(width: 120, height: 10).frame(height: 16)
                MobilePRSkeleton(width: index % 2 == 0 ? nil : 220, height: 14).frame(height: 21)
                MobilePRSkeleton(width: 90, height: 10).frame(minHeight: 20)
            }
            .padding(.vertical, 10)
        }
        .redacted(reason: .placeholder)
    }
}

/// Erreurs par projet d'une liste : une seule ligne repliée (« 2 projects couldn't load »),
/// le détail par projet à l'ouverture. Un projet sans remote n'en produit pas.
struct MobileListErrorsSummary: View {
    let errors: [(project: String, message: String)]
    @State private var expanded = false

    static func visible(_ raw: [(project: String, message: String)]) -> [(project: String, message: String)] {
        raw.filter { !mobileIsNoRemoteError($0.message) }
    }

    var body: some View {
        if !errors.isEmpty {
            Button { withAnimation(MobileMotion.snappy) { expanded.toggle() } } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.scaled(14)).foregroundStyle(MStyle.muted)
                        Text(errors.count == 1 ? "\(errors[0].project) couldn't load" : "\(errors.count) projects couldn't load")
                            .font(.scaled(13)).foregroundStyle(MStyle.muted).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.scaled(11)).foregroundStyle(MStyle.muted)
                    }
                    if expanded {
                        ForEach(Array(errors.enumerated()), id: \.offset) { _, e in
                            Text("\(e.project): \(e.message)").font(.scaled(12)).foregroundStyle(MStyle.muted)
                                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }
                    }
                }
                .frame(minHeight: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(errors.count == 1 ? "\(errors[0].project) couldn't load" : "\(errors.count) projects couldn't load")
            .accessibilityHint(expanded ? "Hide details" : "Show details")
            .listRowBackground(MStyle.screen)
            .listRowSeparator(.hidden)
        }
    }
}

/// `gh` sans remote : le projet n'a pas de dépôt distant, ce n'est pas une panne.
func mobileIsNoRemoteError(_ message: String) -> Bool {
    let m = message.lowercased()
    return m.contains("no git remotes found") || m.contains("none of the git remotes configured")
}

/// Requête annulée (changement de filtre, écran quitté) : rien à afficher.
func mobileIsCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let u = error as? URLError, u.code == .cancelled { return true }
    return Task.isCancelled
}
