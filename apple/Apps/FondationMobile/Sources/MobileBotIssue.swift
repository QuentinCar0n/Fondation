import FondationKit
import SwiftUI

// [bots] What keeps a bot from working, on iPhone and iPad: a calm card (icon, short title, one
// line, one clear action), a compact pill for the page's bar, and a "How to fix" sheet that walks
// through System Settings on the Mac. Built from `BotIssue` (FondationKit).

/// Tint of an issue: amber when the user can fix it, neutral for the global stop.
private extension BotIssue {
    var tint: Color {
        switch kind {
        case .allStopped: T3M.muted
        case .permission, .other: T3M.warning
        }
    }
}

/// The issue card: icon, title, one line, then the actions.
struct MobileBotIssueCard: View {
    let issue: BotIssue
    var busy = false
    /// "Try again" for a blocked bot, "Resume all" for the global stop.
    let primary: () -> Void
    @State private var showFix = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: issue.symbol)
                    .font(.scaled(17, weight: .semibold))
                    .foregroundStyle(issue.tint)
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(issue.tint.opacity(0.14)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(issue.title)
                        .font(.scaled(16, weight: .semibold))
                        .foregroundStyle(T3M.fg)
                    Text(issue.message)
                        .font(.scaled(14))
                        .foregroundStyle(T3M.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = issue.detail {
                        Text(detail)
                            .font(.scaled(12.5))
                            .foregroundStyle(T3M.muted)
                            .lineLimit(3)
                            .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 8) {
                switch issue.kind {
                case .permission:
                    issueButton("How to fix", prominent: true) { showFix = true }
                    issueButton("Try again", icon: "arrow.clockwise", action: primary)
                case .other:
                    issueButton("Try again", icon: "arrow.clockwise", prominent: true, action: primary)
                case .allStopped:
                    issueButton("Resume all", icon: "play.fill", prominent: true, action: primary)
                }
            }
            .padding(.leading, 52)
        }
        .padding(16)
        // A solid card of the data visual language (L8 error state): never a red screen.
        .background(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).fill(MobileBotSurface.card))
        .overlay(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous).strokeBorder(T3M.borderSubtle, lineWidth: 0.5))
        .sheet(isPresented: $showFix) {
            if case .permission(let permission) = issue.kind {
                MobileBotFixSheet(permission: permission) {
                    showFix = false
                    primary()
                }
            }
        }
    }

    private func issueButton(_ title: String, icon: String? = nil, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.scaled(12, weight: .bold)) }
                Text(title).font(.scaled(14, weight: .semibold))
            }
            .foregroundStyle(prominent ? T3M.inverseFg : T3M.fg)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(Capsule().fill(prominent ? T3M.fg : T3M.fg.opacity(0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .opacity(busy ? 0.45 : 1)
    }
}

/// Compact pill for the page's bar: a dot, the issue's title, a chevron.
struct MobileBotIssuePill: View {
    let issue: BotIssue
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle().fill(issue.tint).frame(width: 7, height: 7)
                Text(issue.title)
                    .font(.scaled(13, weight: .medium))
                    .foregroundStyle(T3M.fg)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.scaled(10, weight: .bold))
                    .foregroundStyle(T3M.tertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .mobileGlassCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(issue.title)
        .accessibilityHint("Shows how to fix it")
    }
}

/// "How to fix" for a missing permission: three steps on the Mac, then Try again.
struct MobileBotFixSheet: View {
    let permission: BotPermission
    let onTryAgain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: permission.symbol)
                .font(.scaled(26, weight: .medium))
                .foregroundStyle(T3M.warning)
                .frame(width: 60, height: 60)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(T3M.warning.opacity(0.14)))
                .frame(maxWidth: .infinity)
                .padding(.top, 26)
                .accessibilityHidden(true)
            Text("Turn on \(permission.title)")
                .font(.scaled(26, weight: .semibold, design: .serif))
                .foregroundStyle(T3M.fg)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
            Text("On your Mac. It takes a few seconds.")
                .font(.scaled(15))
                .foregroundStyle(T3M.muted)
                .frame(maxWidth: .infinity)
                .padding(.top, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    step(1, "Open System Settings") {
                        pathChips
                    }
                    step(2, "Turn on \(BotPermission.helperName)") {
                        toggleRow
                    }
                    step(3, "Come back here") {
                        Text("Fondation notices on its own. If the bot does not start, tap Try again.")
                            .font(.scaled(14))
                            .foregroundStyle(T3M.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            Button(action: onTryAgain) {
                Text("Try again")
                    .font(.scaled(17, weight: .semibold))
                    .foregroundStyle(T3M.inverseFg)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(T3M.fg, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 16)
            .padding(.bottom, 8)
        }
        .padding(.horizontal, 24)
        .presentationDetents([.fraction(0.82), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(T3M.screen)
    }

    private func step<Content: View>(_ n: Int, _ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(n)")
                .font(.scaled(14, weight: .semibold, design: .rounded))
                .foregroundStyle(T3M.fg)
                .frame(width: 28, height: 28)
                .background(Circle().fill(T3M.fg.opacity(0.1)))
            VStack(alignment: .leading, spacing: 9) {
                Text(title)
                    .font(.scaled(16, weight: .semibold))
                    .foregroundStyle(T3M.fg)
                    .padding(.top, 4)
                content()
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    /// Privacy & Security › Screen Recording, as chips (the step's title names System Settings).
    private var pathChips: some View {
        HStack(spacing: 5) { chipsContent }
    }

    private var chipParts: [String] { Array(permission.settingsPath.dropFirst()) }

    @ViewBuilder private var chipsContent: some View {
        ForEach(Array(chipParts.enumerated()), id: \.offset) { i, part in
            HStack(spacing: 5) {
                if i > 0 {
                    Image(systemName: "chevron.right")
                        .font(.scaled(9, weight: .bold))
                        .foregroundStyle(T3M.tertiary)
                }
                Text(part)
                    .font(.scaled(13, weight: .medium))
                    .foregroundStyle(i == chipParts.count - 1 ? T3M.fg : T3M.muted)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(Capsule().fill(T3M.fg.opacity(i == chipParts.count - 1 ? 0.12 : 0.06)))
            }
        }
    }

    /// A small picture of the switch to turn on.
    private var toggleRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "cursorarrow.rays")
                .font(.scaled(13, weight: .semibold))
                .foregroundStyle(T3M.fg)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(T3M.fg.opacity(0.12)))
            Text(BotPermission.helperName)
                .font(.scaled(14))
                .foregroundStyle(T3M.fg)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            Capsule().fill(Color(red: 0.2, green: 0.78, blue: 0.35))
                .frame(width: 38, height: 22)
                .overlay(alignment: .trailing) { Circle().fill(.white).padding(2) }
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(T3M.groupedCard))
        .accessibilityHidden(true)
    }
}
