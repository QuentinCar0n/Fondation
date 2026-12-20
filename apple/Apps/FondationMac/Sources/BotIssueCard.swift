import AppKit
import FondationKit
import SwiftUI

// [bots] What keeps a bot from working, on the Mac: a calm card with an icon, a short title, one
// line, the path in System Settings as chips and one clear action ("Open System Settings").
// Built from `BotIssue` (FondationKit). The daemon lifts a permission block on its own once the
// permission is granted; the header's "Try again" asks it now.
struct BotIssueCard: View {
    @Environment(\.colorScheme) private var scheme
    let issue: BotIssue
    var busy = false
    /// "Resume all" for the global stop. A blocked bot's "Try again" stays in the page's header.
    var primary: (() -> Void)? = nil

    private var tint: Color {
        switch issue.kind {
        case .allStopped: FStyle.textMuted(scheme)
        case .permission, .other: FondationPalette.amber
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: issue.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.14)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(issue.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(FStyle.fg(scheme))
                Text(issue.message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(FStyle.textMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                if case .permission(let permission) = issue.kind {
                    pathChips(permission).padding(.top, 5)
                }
                if let detail = issue.detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(FStyle.textMuted(scheme).opacity(0.8))
                        .lineLimit(2)
                        .help(detail)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                switch issue.kind {
                case .permission(let permission):
                    if let url = permission.settingsURL {
                        SSmallButton("Open System Settings", prominent: true) { NSWorkspace.shared.open(url) }
                            .help("Opens Privacy & Security, \(permission.title)")
                    }
                case .other:
                    EmptyView()
                case .allStopped:
                    if let primary {
                        SSmallButton("Resume all", icon: "play.fill", prominent: true, action: primary)
                            .disabled(busy)
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        // A solid card of the data visual language (L8 error state).
        .background(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).fill(DataSurface.card(scheme)))
        .overlay(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
    }

    /// System Settings › Privacy & Security › Screen Recording › Fondation Computer Helper.
    private func pathChips(_ permission: BotPermission) -> some View {
        let parts = permission.settingsPath + [BotPermission.helperName]
        return HStack(spacing: 4) {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                if i > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(FStyle.textMuted(scheme).opacity(0.7))
                }
                Text(part)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(i == parts.count - 1 ? FStyle.fg(scheme) : FStyle.textMuted(scheme))
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(Capsule().fill(FStyle.fg(scheme).opacity(i == parts.count - 1 ? 0.1 : 0.05)))
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("In \(permission.settingsPath.joined(separator: ", ")), turn on \(BotPermission.helperName)")
    }
}
