import FondationKit
import SwiftUI

/// "Health" row of the sidebar's primary nav (under Search), like the Claude app's Health item.
struct SidebarHealthNavRow: View {
    let active: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "heart.text.square")
                    .font(.system(size: 14, weight: .regular))
                    .frame(width: 16, height: 16)
                    .foregroundStyle(active ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                Text("Health")
                    .font(.system(size: 14, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
                Spacer(minLength: 0)
            }
            .padding(.leading, 8)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(FStyle.fg(scheme).opacity(active ? (scheme == .dark ? 0.08 : 0.07) : hover ? 0.04 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .padding(.bottom, 4)
        .help("Health")
        .accessibilityLabel("Health")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// The Health page in the main pane, fed by the daemon (`/api/health-data`). The Mac has no HealthKit:
/// data arrives from the iPhone over Fondation Connect.
struct MacHealthPage: View {
    @Bindable var store: FondationStoreViewModel
    let onOpenThread: (ThreadSummary) -> Void
    @State private var model = HealthModel.shared

    var body: some View {
        HealthPage(model: model, platform: .mac, chats: store.healthChats,
                   onAsk: { title, message in
                       Task {
                           guard let tid = await store.startHealthChat(title: title, message: message) else { return }
                           if let t = store.shell?.activeThreads.first(where: { $0.id == tid }) { onOpenThread(t) }
                       }
                   },
                   onOpenChat: { id in
                       if let t = store.shell?.activeThreads.first(where: { $0.id == id }) { onOpenThread(t) }
                   })
            .task(id: store.baseURL) { await model.load(store.baseURL) }
            .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
                Task { await model.load(nil) }
            }
    }
}
