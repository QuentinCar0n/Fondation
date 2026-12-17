import FondationKit
import SwiftUI

// Bureau à distance : ligne « Mac » en tête de l'écran Devices, visible quand le démon répond
// `enabled` à `/api/desktop/status`. Un toucher ouvre RemoteDesktopView en plein écran.

struct MobileRemoteDesktopEntry: View {
    @Bindable var store: FondationStoreViewModel
    @State private var status: DesktopStatus?
    @State private var open = false

    var body: some View {
        // Jamais vide : un `.task` sur une vue vide ne part pas, et l'état ne serait jamais lu.
        VStack(spacing: 0) {
            if let s = status, s.enabled {
                Button { open = true } label: { row(s) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows and controls the Mac's screen")
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .task(id: store.baseURL) {
            // Relu toutes les 10 s : l'interrupteur se change sur le Mac.
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .fullScreenCover(isPresented: $open, onDismiss: { Task { await reload() } }) {
            RemoteDesktopView(store: store) { open = false }
        }
    }

    private func reload() async {
        status = await store.desktopStatus()
    }

    private func row(_ s: DesktopStatus) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 16)).foregroundStyle(T3M.fg)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mac").font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                Text(detail(s)).font(.system(size: 12)).foregroundStyle(T3M.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(T3M.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }

    private func detail(_ s: DesktopStatus) -> String {
        if s.helper != "connected" && s.helper != "not_running" { return "Remote desktop · helper unavailable" }
        if let p = s.permissions, !p.allGranted { return "Remote desktop · permissions needed on the Mac" }
        let display = s.displays.first { $0.main } ?? s.displays.first
        var parts = ["Remote desktop"]
        if let display { parts.append(display.name) }
        if !s.sessions.isEmpty { parts.append(s.sessions.count == 1 ? "1 session" : "\(s.sessions.count) sessions") }
        return parts.joined(separator: " · ")
    }
}
