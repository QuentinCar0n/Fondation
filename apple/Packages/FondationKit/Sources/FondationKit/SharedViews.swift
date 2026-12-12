import SwiftUI

public struct TurnItemRow: View {
    @Environment(\.colorScheme) private var scheme
    public let item: TurnItem
    public let onApprove: (String, Bool) -> Void
    @State private var expanded = false

    public init(item: TurnItem, onApprove: @escaping (String, Bool) -> Void) {
        self.item = item
        self.onApprove = onApprove
    }

    public var body: some View {
        switch item.kind.type {
        case "user_message":
            HStack {
                Spacer(minLength: 48)
                Text(item.kind.text ?? "")
                    .font(.system(size: 13.5))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(FondationPalette.userBubble(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

        case "assistant_message":
            VStack(alignment: .leading, spacing: 6) {
                Text(LocalizedStringKey(item.kind.text ?? ""))
                    .font(.system(size: 14))
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case "command_execution":
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text("Running \(item.kind.command ?? "")")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if let ms = item.kind.durationMs {
                            Text("\(ms) ms")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)

                if expanded {
                    Text("Exit code: \(item.kind.exitCode ?? 0)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(FondationPalette.surfaceCard(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

        case "approval_request":
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "terminal.fill")
                        .foregroundStyle(FondationPalette.terracotta)
                    Text(item.kind.title ?? "Approbation requise")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if let d = item.kind.hookDigest {
                        Text("hook \(d.prefix(8))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                if let cmd = item.kind.command {
                    Text(cmd)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(FondationPalette.userBubble(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                if let reqId = item.kind.requestId {
                    HStack(spacing: 8) {
                        Button("Approuver") { onApprove(reqId, true) }
                            .buttonStyle(.borderedProminent)
                            .tint(FondationPalette.terracotta)
                        Button("Refuser") { onApprove(reqId, false) }
                            .buttonStyle(.bordered)
                    }
                }
            }
            .padding(14)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(FondationPalette.strongBorder(scheme), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))

        case "checkpoint":
            HStack {
                Image(systemName: "flag")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("Checkpoint · \(item.kind.gitRef ?? "")")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("+\(item.kind.added ?? 0)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(FondationPalette.doneGreen)
                Text("-\(item.kind.removed ?? 0)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(FondationPalette.diffRed)
            }
            .padding(.vertical, 4)

        case "error":
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(FondationPalette.diffRed)
                Text(item.kind.message ?? "Erreur")
                    .font(.system(size: 12.5))
                    .foregroundStyle(FondationPalette.diffRed)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FondationPalette.diffRed.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 8))

        default:
            EmptyView()
        }
    }
}

public struct DiffInspectorView: View {
    @Environment(\.colorScheme) private var scheme
    public let files: [DiffFile]
    public let onSendComment: (String) -> Void
    @State private var commentText = ""
    @State private var activeFile: String?

    public init(files: [DiffFile], onSendComment: @escaping (String) -> Void) {
        self.files = files
        self.onSendComment = onSendComment
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if files.isEmpty {
                    Text("Aucune modification dans le workspace.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .padding(16)
                } else {
                    ForEach(files) { file in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text(file.path)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                Spacer()
                                Text("+\(file.added)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(FondationPalette.doneGreen)
                                Text("-\(file.removed)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(FondationPalette.diffRed)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(FondationPalette.surfaceCard(scheme))

                            ForEach(file.hunks, id: \.header) { hunk in
                                Text(hunk.header)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)

                                ForEach(hunk.lines, id: \.self) { line in
                                    HStack(spacing: 6) {
                                        Text(line.kind == "add" ? "+" : (line.kind == "del" ? "-" : " "))
                                            .frame(width: 12)
                                        Text(line.content)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(
                                        line.kind == "add" ? FondationPalette.doneGreen
                                        : (line.kind == "del" ? FondationPalette.diffRed : .primary)
                                    )
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        line.kind == "add" ? FondationPalette.doneGreen.opacity(0.1)
                                        : (line.kind == "del" ? FondationPalette.diffRed.opacity(0.1) : .clear)
                                    )
                                }
                            }

                            HStack(spacing: 6) {
                                TextField("Commenter \(file.path) pour l'agent…", text: $commentText)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12))
                                Button("Envoyer") {
                                    let msg = "Review on \(file.path): \(commentText)"
                                    commentText = ""
                                    onSendComment(msg)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .tint(FondationPalette.terracotta)
                                .disabled(commentText.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                            .padding(8)
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(FondationPalette.hairline(scheme), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding(12)
        }
    }
}
