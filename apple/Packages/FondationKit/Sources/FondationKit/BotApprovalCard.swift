import SwiftUI

// [bots] The design v4 bot approval card became ApprovalCard (ApprovalCard.swift, [CORE-1]), shared
// with thread cards. What stays here is bot only: the "Always allow" offer line and adding an app.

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
