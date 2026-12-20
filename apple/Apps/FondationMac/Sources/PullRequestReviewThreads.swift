import AppKit
import FondationKit
import SwiftUI

// ── Fils de revue dans l'onglet Code d'une PR (annotations) ──
// Reply, Resolve / Unresolve, Edit (ses propres commentaires), Add to chat, Load more comments,
// commentaires en attente ("Pending. Sent when you submit the review", "Discard this comment")
// et "Conversations not on the current diff".

struct PrReviewComment: Decodable, Identifiable, Hashable {
    let id: String
    let databaseId: UInt64?
    let author: String
    let body: String
    let createdAt: String
    let url: String
    enum CodingKeys: String, CodingKey { case id, author, body, url, databaseId = "database_id", createdAt = "created_at" }
}

struct PrReviewThread: Decodable, Identifiable, Hashable {
    let id: String
    let resolved: Bool
    let outdated: Bool
    let path: String
    let line: UInt64?
    let side: String
    let totalComments: UInt64
    let comments: [PrReviewComment]
    enum CodingKeys: String, CodingKey { case id, resolved, outdated, path, line, side, comments, totalComments = "total_comments" }
}

func prFetchReviewThreads(base: URL, projectId: String, number: UInt64, comments: Int = 20) async -> [PrReviewThread]? {
    var c = URLComponents(url: base.appendingPathComponent("api/activity/projects/\(projectId)/prs/\(number)/review-threads"),
                          resolvingAgainstBaseURL: false)
    c?.queryItems = [URLQueryItem(name: "comments", value: String(comments))]
    guard let url = c?.url, let (data, resp) = try? await DaemonClient.shared.data(from: url),
          (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try? JSONDecoder().decode([PrReviewThread].self, from: data)
}

private func prPost(_ base: URL, _ path: String, _ body: [String: Any], fallback: String) async -> String? {
    var req = URLRequest(url: base.appendingPathComponent(path))
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    guard let (data, resp) = try? await DaemonClient.shared.data(for: req) else { return fallback }
    if (resp as? HTTPURLResponse)?.statusCode == 200 { return nil }
    return String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
}

/// Reply / resolve / unresolve. Le bouton vaut confirmation. Renvoie le message d'erreur, ou nil.
func prThreadAction(base: URL, projectId: String, thread: String, action: String, body: String = "") async -> String? {
    await prPost(base, "api/activity/projects/\(projectId)/review-threads/\(thread)/action",
                 ["action": action, "body": body, "confirmed": true],
                 fallback: action == "reply" ? "Reply could not be posted" : "The conversation could not be updated")
}

func prEditReviewComment(base: URL, projectId: String, id: UInt64, body: String) async -> String? {
    await prPost(base, "api/activity/projects/\(projectId)/review-comments/\(id)/edit", ["body": body, "confirmed": true],
                 fallback: "The comment could not be saved")
}

/// Carte d'un fil de revue, sous la ligne commentée.
struct PrReviewThreadCard: View {
    @Environment(\.colorScheme) private var scheme
    let thread: PrReviewThread
    let viewer: String?
    var showPath = false
    let onReply: (String) async -> String?
    let onToggleResolved: () -> Void
    let onEdit: (UInt64, String) async -> String?
    let onAddToChat: (PrReviewComment) -> Void
    let onLoadMore: () -> Void

    @State private var expanded = false
    @State private var replying = false
    @State private var reply = ""
    @State private var editing: String?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if thread.resolved && !expanded {
                Button { expanded = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle").font(.system(size: 11))
                        Text("Resolved conversation").font(FStyle.small)
                        if let first = thread.comments.first { Text(first.author).font(FStyle.small).foregroundStyle(FStyle.textDim(scheme)) }
                        Spacer()
                    }
                    .foregroundStyle(AU.muted(scheme))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Resolved conversation")
            } else {
                if showPath || thread.outdated {
                    HStack(spacing: 6) {
                        if showPath {
                            Text("\(thread.path)\(thread.line.map { ":\($0)" } ?? "")")
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(AU.muted(scheme))
                        }
                        if thread.outdated { Text("Outdated").font(FStyle.small).foregroundStyle(FStyle.textDim(scheme)) }
                    }
                }
                ForEach(thread.comments) { c in commentView(c) }
                if UInt64(thread.comments.count) < thread.totalComments {
                    Button("Load more comments", action: onLoadMore)
                        .buttonStyle(.plain).font(FStyle.small).foregroundStyle(FStyle.working)
                }
                if let error { Text(error).font(FStyle.small).foregroundStyle(FStyle.removed) }
                if replying {
                    TextField("Reply", text: $reply, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 12.5)).lineLimit(1...6)
                        .padding(6).background(FStyle.pill(scheme), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel("Reply to this conversation")
                    HStack(spacing: 6) {
                        Spacer()
                        Button("Cancel") { replying = false; reply = "" }
                        Button(busy ? "Posting" : "Reply") { send() }
                            .disabled(busy || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .keyboardShortcut(.return, modifiers: .command)
                            .accessibilityLabel("Post reply")
                    }
                    .controlSize(.small)
                } else {
                    HStack(spacing: 8) {
                        Button("Reply") { replying = true }
                        Button(thread.resolved ? "Unresolve" : "Resolve", action: onToggleResolved)
                        if thread.resolved { Button("Collapse") { expanded = false } }
                        Spacer()
                    }
                    .buttonStyle(.plain).font(FStyle.small).foregroundStyle(AU.fg(scheme))
                }
            }
        }
        .padding(10)
        .background(FStyle.pill(scheme).opacity(0.5))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation on \(thread.path)\(thread.line.map { " line \($0)" } ?? "")")
    }

    @ViewBuilder private func commentView(_ c: PrReviewComment) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(c.author).font(.system(size: 12, weight: .semibold)).foregroundStyle(AU.fg(scheme))
                Text(activityRelative(c.createdAt)).font(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
                Spacer()
                Button { onAddToChat(c) } label: { Image(systemName: "text.bubble").font(.system(size: 11)).frame(width: 20, height: 20) }
                    .buttonStyle(.plain).help("Add to chat").accessibilityLabel("Add to chat")
                if c.author == viewer, c.databaseId != nil {
                    Button { editing = c.id } label: { Image(systemName: "pencil").font(.system(size: 11)).frame(width: 20, height: 20) }
                        .buttonStyle(.plain).help("Edit").accessibilityLabel("Edit")
                }
            }
            .foregroundStyle(AU.muted(scheme))
            if editing == c.id, let id = c.databaseId {
                PrCommentEditor(text: c.body, saving: busy, onSave: { save(id, $0) }, onCancel: { editing = nil })
            } else {
                Text(c.body).font(.system(size: 12.5)).foregroundStyle(AU.fg(scheme)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func send() {
        busy = true
        Task {
            let err = await onReply(reply)
            busy = false
            error = err
            if err == nil { reply = ""; replying = false }
        }
    }

    private func save(_ id: UInt64, _ body: String) {
        busy = true
        Task {
            let err = await onEdit(id, body)
            busy = false
            error = err
            if err == nil { editing = nil }
        }
    }
}

/// Commentaire de ligne en attente (Add to review) : envoyé avec la revue.
struct PrPendingCommentCard: View {
    @Environment(\.colorScheme) private var scheme
    let ref: String
    var body_: String? = nil
    let onDiscard: () -> Void
    init(ref: String, body: String? = nil, onDiscard: @escaping () -> Void) {
        self.ref = ref; self.body_ = body; self.onDiscard = onDiscard
    }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(FStyle.working)
            VStack(alignment: .leading, spacing: 2) {
                Text(ref).font(.system(size: 11, design: .monospaced)).foregroundStyle(AU.fg(scheme))
                if let body_, !body_.isEmpty {
                    Text(body_).font(.system(size: 12.5)).foregroundStyle(AU.fg(scheme)).lineLimit(4)
                }
                Text("Pending. Sent when you submit the review").font(FStyle.small).foregroundStyle(AU.muted(scheme))
            }
            Spacer()
            Button(action: onDiscard) { Image(systemName: "trash").font(.system(size: 11)).frame(width: 20, height: 20) }
                .buttonStyle(.plain).help("Discard this comment").accessibilityLabel("Discard this comment")
        }
        .padding(8)
        .background(FStyle.working.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.working.opacity(0.35), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10).padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}
