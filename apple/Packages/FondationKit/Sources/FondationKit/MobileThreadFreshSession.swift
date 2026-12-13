import SwiftUI

// [ios-threads] T3 ThreadFeed ThreadContextDivider "New session" (arrow.clockwise): the fresh context
// starts after it (daemon notice `system_notice` level `fresh_session`, from POST .../fresh-session).
public extension TurnItem {
    var isFreshSessionDivider: Bool { kind.type == "system_notice" && kind.level == "fresh_session" }
}

struct TimelineFreshSessionDivider: View {
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.secondary.opacity(0.25)).frame(height: 1)
            Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Text("New session").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).fixedSize()
            Rectangle().fill(Color.secondary.opacity(0.25)).frame(height: 1)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("New session")
    }
}
