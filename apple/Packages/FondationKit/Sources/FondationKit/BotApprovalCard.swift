import SwiftUI

// [bots] Design v4 approval card, in the bot's thread (iPhone and Mac): an amber dot and "Needs you",
// the bot's own words, one small line when the app is new for the bot, the screenshot when there is
// one, then two capsules. "Not now" answers deny; "Go" answers approve_session, so it covers the
// rest of the task. The composer stays visible under it. Once answered, the thread keeps the gray
// trace ("Approved for this session · Open TextEdit").

public struct BotApprovalCard: View {
    @Environment(\.colorScheme) private var scheme
    let message: String
    let newAppLine: String?
    let previewPath: String?
    let previewTarget: [Double]?
    let disabled: Bool
    let footnote: String?
    let onNotNow: () -> Void
    let onGo: () -> Void

    /// - message: the bot's latest assistant message of the turn (`BotApprovalCardText.message`).
    /// - newAppLine: "TextEdit is new for Ops" (`BotApprovalCardText.newAppLine`), or nil.
    /// - footnote: a short gray line under the buttons ("This connection cannot respond to approvals.").
    public init(message: String, newAppLine: String?, previewPath: String?, previewTarget: [Double]?,
                disabled: Bool, footnote: String? = nil, onNotNow: @escaping () -> Void, onGo: @escaping () -> Void) {
        self.message = message
        self.newAppLine = newAppLine
        self.previewPath = previewPath
        self.previewTarget = previewTarget
        self.disabled = disabled
        self.footnote = footnote
        self.onNotNow = onNotNow
        self.onGo = onGo
    }

    private var dark: Bool { scheme == .dark }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(BotStyle.amber).frame(width: 6, height: 6)
                Text("Needs you").font(.system(size: 11, weight: .semibold)).tracking(0.2).foregroundStyle(BotStyle.amber)
            }
            .accessibilityElement(children: .combine)
            Text(message)
                .font(.system(size: 15, weight: .medium))
                .lineSpacing(2)
                .foregroundStyle(Color.primary)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            if let newAppLine {
                Text(newAppLine).font(.system(size: 12)).foregroundStyle(Color.secondary).padding(.top, 4)
            }
            if let previewPath {
                BotApprovalPreview(path: previewPath, target: previewTarget, maxHeight: 180)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.top, 10)
            }
            HStack(spacing: 8) {
                capsule("Not now", fill: Color.primary.opacity(dark ? 0.09 : 0.06), label: Color.primary, action: onNotNow)
                    .accessibilityIdentifier("fd.approval.decline") // E2E contract
                capsule("Go", fill: dark ? .white : .black, label: dark ? .black : .white, action: onGo)
                    .accessibilityIdentifier("fd.approval.approve") // E2E contract
                    .accessibilityHint("Approves this action and the rest of the task")
            }
            .padding(.top, 12)
            .disabled(disabled)
            .opacity(disabled ? 0.5 : 1)
            if let footnote {
                Text(footnote).font(.system(size: 12)).foregroundStyle(Color.secondary).padding(.top, 8)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(dark ? Color(white: 0.067) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(Color.primary.opacity(dark ? 0.2 : 0.12), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Needs you")
    }

    private func capsule(_ title: String, fill: Color, label: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(label)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(BotCapsulePressStyle())
        .accessibilityLabel(title)
    }
}

/// "TextEdit approved twice. Always allow": one gray line in the thread, the link adds the app to
/// the bot's allowed apps.
public struct BotAlwaysAllowLine: View {
    let appName: String
    let busy: Bool
    let onAllow: () -> Void

    public init(appName: String, busy: Bool, onAllow: @escaping () -> Void) {
        self.appName = appName
        self.busy = busy
        self.onAllow = onAllow
    }

    public var body: some View {
        HStack(spacing: 4) {
            Text(BotGoCounter.offerText(appName: appName)).foregroundStyle(Color.primary.opacity(0.85))
            Button(action: onAllow) {
                Text("Always allow").underline().foregroundStyle(Color.primary)
                    .frame(minHeight: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .opacity(busy ? 0.5 : 1)
            .accessibilityHint("Adds \(appName) to the apps this bot may use")
            Spacer(minLength: 0)
        }
        .font(.system(size: 12.5))
        .accessibilityElement(children: .contain)
    }
}

/// Dims a pressed capsule.
struct BotCapsulePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// "Always allow": adds `bundleId` to the bot's allowed apps (`PATCH /api/bots/{id}`), from the
    /// bot as the daemon has it now. Nil when stored (or already there), else the refusal.
    func allowBotApp(_ botId: String, bundleId: String) async -> BotsAPIError? {
        guard let fresh = await botDetail(botId)?.bot else {
            return BotsAPIError(status: 0, message: "Could not read the bot from the daemon")
        }
        guard let body = BotSettingsPatch.body(applying: .addApp(bundleId), to: fresh, home: "~") else { return nil }
        return await updateBotError(botId, patch: body)
    }
}
