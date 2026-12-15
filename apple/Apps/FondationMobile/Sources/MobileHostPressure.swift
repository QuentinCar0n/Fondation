import SwiftUI
import FondationKit

// Area ios-lists: T3 iOS host pressure.
// - HostPressurePill.tsx: "<machine> is low on memory" notice. [notices] Mobile-native form in
//   MobileNoticeCenter.swift: compact glass pill at the top of the Chats list, a tap opens a sheet
//   (explanation, heaviest agents with "Force stop", "Dismiss notice" Until it clears / 1 hour / Tomorrow
//   in a confirmation dialog), a swipe up hides it until it clears.
// - ThreadHostPressureIcon.tsx: amber triangle on the row of a heavy agent's thread, tap explains.
// Data: `GET /api/host-pressure` of the daemon (crates/fondation-remote/src/host_pressure.rs).

struct MobileHostPressureAgent: Decodable, Equatable, Identifiable {
    let thread_id: String?
    let agent: String
    let memory_bytes: UInt64
    /// Cœurs CPU utilisés (démon récent).
    var cpu_cores: Double? = nil
    var id: String { thread_id ?? agent }

    /// T3 hostPressureAgentUsage : mémoire, ou cœurs quand le démon classe par CPU.
    func usage(rankedBy: String?) -> String {
        guard rankedBy == "cpu", let c = cpu_cores else { return MobileHostPressure.bytes(memory_bytes) }
        let n = c.formatted(.number.precision(.fractionLength(0...1)))
        return c == 1 ? "\(n) core" : "\(n) cores"
    }
}

struct MobileHostPressureSample: Decodable, Equatable {
    let kinds: [String]
    let disk_free_bytes: UInt64?
    let heaviest_agents: [MobileHostPressureAgent]
    var ranked_by: String? = nil
}

@MainActor
@Observable
final class MobileHostPressure {
    static let shared = MobileHostPressure()
    private(set) var sample: MobileHostPressureSample?
    /// Kinds hidden until the pressure clears; hide-until date for "1 hour" / "Tomorrow".
    private var hiddenUntilClear: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "fondation.hostPressure.untilClear") ?? [])
    private var hiddenUntil: Double = UserDefaults.standard.double(forKey: "fondation.hostPressure.until")

    func refresh(baseURL: URL) async {
        // [ios-misc] FONDATION_PRESSURE_SAMPLE (JSON d'un échantillon) : agent partagé "(shared)" et
        // Force stop d'un thread absent du démon (alerte d'échec), cas que le démon de démo ne produit pas.
        // Valeur en base64 : un argument de lancement JSON brut est lu comme une plist et perdu.
        if let raw = UserDefaults.standard.string(forKey: "FONDATION_PRESSURE_SAMPLE"),
           let s = try? JSONDecoder().decode(MobileHostPressureSample.self, from: Data(base64Encoded: raw) ?? Data(raw.utf8)) {
            if s != sample { sample = s }
            return
        }
        let url = baseURL.appendingPathComponent("api/host-pressure")
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let s = try? JSONDecoder().decode(MobileHostPressureSample.self, from: data) else { return }
        // A kind that cleared may warn again next time (host-pressure-dismissals "untilClear").
        let cleared = hiddenUntilClear.subtracting(s.kinds)
        if !cleared.isEmpty { hiddenUntilClear.subtract(cleared); save() }
        if s != sample { sample = s }
    }

    /// Severe kinds not hidden on this device, in T3 order.
    func shownKinds(now: Date = Date()) -> [String] {
        guard let s = sample, now.timeIntervalSince1970 >= hiddenUntil else { return [] }
        return s.kinds.filter { !hiddenUntilClear.contains($0) }
    }

    enum Hide { case untilClear, hour, tomorrow }

    func hide(_ choice: Hide) {
        switch choice {
        case .untilClear: hiddenUntilClear.formUnion(sample?.kinds ?? [])
        case .hour: hiddenUntil = Date().addingTimeInterval(3600).timeIntervalSince1970
        case .tomorrow:
            let start = Calendar.current.startOfDay(for: Date().addingTimeInterval(86400))
            hiddenUntil = start.addingTimeInterval(9 * 3600).timeIntervalSince1970
        }
        save()
    }

    private func save() {
        UserDefaults.standard.set(Array(hiddenUntilClear), forKey: "fondation.hostPressure.untilClear")
        UserDefaults.standard.set(hiddenUntil, forKey: "fondation.hostPressure.until")
    }

    /// hostPressureRanking: memory unless only CPU or IO strain the machine.
    var rankedByMemory: Bool {
        let k = sample?.kinds ?? []
        return k.contains("memory") || k.contains("disk") || !(k.contains("cpu") || k.contains("io"))
    }

    /// hostPressureCulprit: the thread's agent among the heaviest while memory or CPU is short.
    func culprit(_ threadId: String) -> MobileHostPressureAgent? {
        guard let s = sample, s.kinds.contains(where: { ["memory", "cpu", "io"].contains($0) }) else { return nil }
        return s.heaviest_agents.first { $0.thread_id == threadId }
    }

    nonisolated static func bytes(_ b: UInt64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .decimal
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f.string(fromByteCount: Int64(b))
    }

    static func kindTitle(_ kind: String, name: String?) -> String {
        switch kind {
        case "memory": return name.map { "\($0) is low on memory" } ?? "Low on memory"
        case "disk": return name.map { "\($0) is almost out of disk space" } ?? "Almost out of disk space"
        default: return name.map { "\($0) is overloaded" } ?? "Machine overloaded"
        }
    }

    static func explanation(_ kind: String, diskFree: UInt64?) -> String {
        switch kind {
        case "memory":
            return "Agents keep waiting while the system frees up memory, so they may stop responding. Stopping the largest agent helps the rest."
        case "disk":
            if let free = diskFree {
                return "\(bytes(free)) left where Fondation keeps its data and worktrees. Agents fail once it is full. Remove worktrees you no longer need."
            }
            return "Agents fail once the disk is full. Remove worktrees you no longer need."
        case "cpu": return "Work waits for a free CPU most of the time, so agents and builds run slowly."
        default: return "Work waits on disk reads and writes most of the time, so agents run slowly."
        }
    }
}

/// HostPressureAgentRow: thread title (link), memory, "Force stop" with confirmation.
struct MobileHostPressureAgentRow: View {
    let store: FondationStoreViewModel
    let agent: MobileHostPressureAgent
    let onOpenThread: (String) -> Void
    @State private var confirm = false
    @State private var stopping = false
    @State private var failed = false

    private var name: String {
        if let id = agent.thread_id, let t = store.shell?.activeThreads.first(where: { $0.id == id }) { return t.title }
        return agent.thread_id == nil ? "\(agent.agent) (shared)" : agent.agent
    }

    var body: some View {
        HStack(spacing: 12) {
            Button { if let id = agent.thread_id { onOpenThread(id) } } label: {
                Text(name).font(.system(size: 13)).foregroundStyle(T3M.fg).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(agent.thread_id == nil)
            Text(agent.usage(rankedBy: MobileHostPressure.shared.sample?.ranked_by)).font(.system(size: 13)).monospacedDigit().foregroundStyle(T3M.muted)
            if agent.thread_id != nil {
                Button { confirm = true } label: {
                    Text(stopping ? "Stopping..." : "Force stop").font(.system(size: 13, weight: .medium)).foregroundStyle(T3M.danger)
                }
                .buttonStyle(.plain)
                .disabled(stopping)
                .opacity(stopping ? 0.5 : 1)
                .accessibilityLabel("Force stop \(name)")
            }
        }
        .confirmationDialog("Force stop the agent?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Force stop", role: .destructive) { forceStop() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Force stop kills \(name)'s processes and ends its turn.")
        }
        .alert("Could not force stop the agent", isPresented: $failed) { Button("OK", role: .cancel) {} }
    }

    private func forceStop() {
        guard let id = agent.thread_id else { return }
        stopping = true
        Task {
            let ok = await store.forceStop(threadId: id)
            stopping = false
            if !ok { failed = true }
            await MobileHostPressure.shared.refresh(baseURL: store.baseURL)
        }
    }
}

/// ThreadHostPressureIcon: amber triangle, tap shows "Low on memory" / "Machine overloaded".
struct MobileThreadHostPressureIcon: View {
    let threadId: String
    @State private var pressure = MobileHostPressure.shared
    @State private var showNote = false

    var body: some View {
        if let a = pressure.culprit(threadId) {
            let usage = MobileHostPressure.bytes(a.memory_bytes)
            let memory = pressure.rankedByMemory
            let title = memory ? "Low on memory" : "Machine overloaded"
            let detail = "Using \(usage) while this machine is \(memory ? "low on memory" : "overloaded"). Stopping it helps the rest."
            Button { showNote = true } label: {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(T3M.warning)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(detail)
            .alert(title, isPresented: $showNote) { Button("OK", role: .cancel) {} } message: { Text(detail) }
        }
    }
}
