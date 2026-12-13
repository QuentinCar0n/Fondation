#if os(iOS)
import SwiftUI
import UIKit

// [ios-threads] Lignes du journal T3 iOS (apps/mobile/src/features/threads/thread-work-log.tsx) :
// - échec du tour : "Provider error" (rose) + heure + message ; limite d'usage "Usage limit reached. Retry after <date> (<zone>)."
//   ou "Usage limit reached." (ambre) ; a11y "<summary>: <message>", indice "Long press to copy.", "Copied" après l'appui long ;
// - "Verify Google account" quand le fournisseur demande une vérification (lien externe) ;
// - "Retry" (a11y "Retry workspace preparation") quand la préparation du worktree a échoué.

struct MobileWorkLogErrorRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Environment(\.timelineRetryWorkspace) private var retryWorkspace
    let item: TurnItem
    @State private var copied = false

    private var warning: Bool { item.kind.code == "usage_limit" }
    private var message: String { item.kind.message ?? "" }
    private static let summary = "Provider error"

    static func resetLabel(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return "Usage limit reached." }
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return "Usage limit reached. Retry after \(f.string(from: d)) (\(TimeZone.current.identifier))."
    }

    private var label: String { warning ? Self.resetLabel(item.kind.resetAtMs) : Self.summary }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(warning ? MT3.warningFg(scheme) : MT3.dangerFg(scheme))
                        .frame(width: 22)
                    Text(label)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(warning ? MT3.warningFg(scheme) : MT3.dangerFg(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if copied {
                        Text("Copied").font(.system(size: 10, weight: .medium)).foregroundStyle(Color.green)
                    }
                    Text(Date(timeIntervalSince1970: TimeInterval(item.createdAtMs) / 1000),
                         format: .dateTime.month(.abbreviated).day().hour().minute())
                        .font(.system(size: 12))
                        .foregroundStyle(MT3.secondaryFg(scheme))
                }
                if !warning {
                    Text(message)
                        .font(.system(size: 14))
                        .foregroundStyle(MT3.fg(scheme))
                        .textSelection(.enabled)
                        .padding(.leading, 28)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(warning ? label : "\(Self.summary): \(message)")
            .accessibilityHint("Long press to copy.")
            .onLongPressGesture(minimumDuration: 0.5) { copy() }
            .accessibilityAction(named: "Copy") { copy() }
            if let retryWorkspace {
                Button { retryWorkspace() } label: {
                    Text("Retry").font(.system(size: 14, weight: .medium)).padding(.horizontal, 14).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("Retry workspace preparation")
                .padding(.leading, 28)
            }
            if let raw = item.kind.verificationUrl, let url = URL(string: raw) {
                // Ouvre une page externe du fournisseur : jamais pressé par les robots de preuve.
                Button { openURL(url) } label: {
                    Text("Verify Google account").font(.system(size: 13, weight: .medium)).padding(.horizontal, 12).padding(.vertical, 5)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .padding(.leading, 28)
            }
        }
    }

    private func copy() {
        UIPasteboard.general.string = warning ? label : "\(Self.summary): \(message)"
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}
#endif
