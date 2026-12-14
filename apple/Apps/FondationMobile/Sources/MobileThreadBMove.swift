import FondationKit
import Observation
import SwiftUI

// [threads-B] Moving a thread to a linked machine (daemon thread_handoff.rs).
// - T3 ThreadHandoffCard.tsx: "Moving to <> when this turn ends" + "Sending a message keeps it here
//   instead." + Keep it here; "Moving to <>…"; "This thread continues on <>" + "This copy is
//   read-only." + Open on <>; "Could not move to <>" + reason + Try again / Dismiss; alerts
//   "Could not cancel the move", "Could not make it a normal thread".
// - AdoptMovedThread: "This thread was moved here over a limited link", "Its agent can change only
//   what <> started here and cannot use this machine's links, until you make it a normal thread.",
//   Make it a normal thread.
// - thread-handoff-row.tsx ThreadMovedDivider: "Thread moved" / "Thread moved from", "from another
//   machine", the two machines with an arrow.

struct MobileThreadBMoveHandoff: Decodable, Equatable {
    let handoffId: String
    let state: String
    let environmentId: String
    let label: String
    let threadId: String?
    let lastError: String?
}

struct MobileThreadBMoveArrival: Decodable, Equatable {
    let fromEnvironmentId: String
    let fromLabel: String
    let afterOrdinal: UInt64
    let limited: Bool
}

struct MobileThreadBMoveState: Decodable, Equatable {
    let handoff: MobileThreadBMoveHandoff?
    let arrival: MobileThreadBMoveArrival?
    let awaitsAdoption: Bool
    /// T3 "Connecting to <machine>…": departed, and the machine does not answer right now.
    var targetConnecting: Bool = false

    enum CodingKeys: String, CodingKey { case handoff, arrival, awaitsAdoption, targetConnecting }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        handoff = try c.decodeIfPresent(MobileThreadBMoveHandoff.self, forKey: .handoff)
        arrival = try c.decodeIfPresent(MobileThreadBMoveArrival.self, forKey: .arrival)
        awaitsAdoption = try c.decodeIfPresent(Bool.self, forKey: .awaitsAdoption) ?? false
        targetConnecting = try c.decodeIfPresent(Bool.self, forKey: .targetConnecting) ?? false
    }
}

struct MobileThreadBMoveOption: Decodable, Identifiable, Equatable {
    var id: String { environmentId }
    let environmentId: String
    let label: String
    let reason: String?
    let projectSelectionRequired: Bool
    let projectChoices: [MobileThreadBMoveProject]
}

struct MobileThreadBMoveProject: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let rootPath: String
}

struct MobileThreadBMoveError: Error { let message: String }

@MainActor @Observable
final class MobileThreadBMoveModel {
    static let shared = MobileThreadBMoveModel()
    private(set) var states: [String: MobileThreadBMoveState] = [:]
    /// Failed moves dismissed on this device (hidden at once, T3 `dismissed`).
    var dismissed: Set<String> = []

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    func departed(_ threadId: String) -> MobileThreadBMoveHandoff? {
        guard let h = states[threadId]?.handoff, h.state == "departed" || h.state == "departing" else { return nil }
        return h
    }

    func refresh(_ base: URL, threadId: String) async {
        guard let (d, r) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/threads/\(threadId)/handoff")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let s = try? Self.decoder.decode(MobileThreadBMoveState.self, from: d) else { return }
        if states[threadId] != s { states[threadId] = s }
    }

    /// nil on success, else the daemon's message (or `fallback`).
    func post(_ base: URL, _ path: String, _ body: [String: Any], fallback: String) async -> String? {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 25
        guard let (d, r) = try? await URLSession.shared.data(for: req), let http = r as? HTTPURLResponse else { return fallback }
        if (200..<300).contains(http.statusCode) { return nil }
        let text = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? fallback : text
    }

    func options(_ base: URL, threadId: String) async -> Result<[MobileThreadBMoveOption], MobileThreadBMoveError> {
        struct R: Decodable { let options: [MobileThreadBMoveOption] }
        guard let (d, r) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/threads/\(threadId)/handoff/options")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let o = try? Self.decoder.decode(R.self, from: d) else { return .failure(.init(message: "Could not ask linked machines.")) }
        return .success(o.options)
    }
}

struct MobileThreadBHandoffCard: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    @State private var retrySheet: ThreadSummary?
    @State private var model = MobileThreadBMoveModel.shared
    @State private var busy = false
    @State private var alert: (title: String, message: String)?

    var body: some View {
        // A zero-height anchor keeps the polling task alive while the card has nothing to show.
        VStack(spacing: 0) { Color.clear.frame(height: 0); content }
            .task(id: threadId) {
                while !Task.isCancelled {
                    await model.refresh(store.baseURL, threadId: threadId)
                    let h = model.states[threadId]?.handoff
                    let fast = h?.state == "pending" || h?.state == "departing"
                    try? await Task.sleep(nanoseconds: fast ? 1_500_000_000 : 4_000_000_000)
                }
            }
            .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(alert?.message ?? "") }
            .sheet(item: $retrySheet) { t in MobileThreadHandoffSheet(store: store, thread: t) }
    }

    @ViewBuilder private var content: some View {
        let s = model.states[threadId]
        if let s, s.handoff == nil, s.awaitsAdoption, let a = s.arrival {
            card {
                Text("This thread was moved here over a limited link").font(.system(size: 14, weight: .bold)).foregroundStyle(T3M.fg)
                Text("Its agent can change only what \(a.fromLabel) started here and cannot use this machine's links, until you make it a normal thread.")
                    .font(.system(size: 14)).foregroundStyle(T3M.muted)
                button("Make it a normal thread", loading: busy) { adopt() }
            }
        } else if let h = s?.handoff, !(h.state == "failed" && model.dismissed.contains(h.handoffId)) {
            card {
                Text(title(h)).font(.system(size: 14, weight: .bold))
                    .foregroundStyle(h.state == "failed" ? T3.hex(0xF87171) : T3M.fg)
                if let d = detail(h) { Text(d).font(.system(size: 14)).foregroundStyle(T3M.muted) }
                switch h.state {
                case "pending":
                    button("Keep it here", loading: busy) { keepHere() }
                case "departed":
                    button("Open on \(h.label)", icon: "arrow.up.right") { openThere(h) }
                case "failed":
                    HStack(spacing: 8) {
                        button("Try again") { retrySheet = store.shell?.activeThreads.first { $0.id == threadId } }
                        Button("Dismiss") { dismiss(h) }
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(T3M.fg)
                            .frame(height: 34).padding(.horizontal, 12).buttonStyle(.plain)
                    }
                default: EmptyView()
                }
            }
        }
    }

    private func title(_ h: MobileThreadBMoveHandoff) -> String {
        switch h.state {
        case "pending": return "Moving to \(h.label) when this turn ends"
        case "departing": return "Moving to \(h.label)…"
        case "departed":
            return MobileThreadBMoveModel.shared.states[threadId]?.targetConnecting == true
                ? "Connecting to \(h.label)…" : "This thread continues on \(h.label)"
        default: return "Could not move to \(h.label)"
        }
    }

    private func detail(_ h: MobileThreadBMoveHandoff) -> String? {
        switch h.state {
        case "pending": return "Sending a message keeps it here instead."
        case "departed": return "This copy is read-only."
        case "failed": return h.lastError
        default: return nil
        }
    }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) { c() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(T3M.screen, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(T3M.border, lineWidth: 1))
            .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func button(_ label: String, icon: String? = nil, loading: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if loading { ProgressView().controlSize(.small) }
                if let icon { Image(systemName: icon).font(.system(size: 12, weight: .semibold)) }
                Text(label).font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(.black).frame(height: 34).padding(.horizontal, 14)
            .background(T3M.fg, in: Capsule())
        }
        .buttonStyle(.plain).disabled(loading)
        .accessibilityLabel(label)
    }

    private func keepHere() {
        busy = true
        Task {
            let err = await model.post(store.baseURL, "api/threads/\(threadId)/handoff/cancel", [:], fallback: "Try again.")
            busy = false
            if let err { alert = ("Could not cancel the move", err) }
            await model.refresh(store.baseURL, threadId: threadId)
        }
    }

    private func dismiss(_ h: MobileThreadBMoveHandoff) {
        model.dismissed.insert(h.handoffId)
        Task {
            _ = await model.post(store.baseURL, "api/threads/\(threadId)/handoff/cancel", ["handoff_id": h.handoffId], fallback: "")
            await model.refresh(store.baseURL, threadId: threadId)
        }
    }

    private func adopt() {
        busy = true
        Task {
            let err = await model.post(store.baseURL, "api/threads/\(threadId)/handoff/adopt", [:], fallback: "Try again.")
            busy = false
            if let err { alert = ("Could not make it a normal thread", err) }
            await model.refresh(store.baseURL, threadId: threadId)
        }
    }

    /// Without a connection to that machine, this one reads the thread over its link (T3 openLinkedRead).
    private func openThere(_ h: MobileThreadBMoveHandoff) {
        guard let tid = h.threadId else { return }
        let title = store.shell?.activeThreads.first { $0.id == threadId }?.title ?? ""
        NotificationCenter.default.post(name: .timelineOpenLinkedThread, object: nil,
                                        userInfo: ["environmentId": h.environmentId, "threadId": tid, "title": title])
    }
}

/// T3 ThreadMovedDivider: drawn as a context handoff is, with the two machines in place of the models.
struct MobileThreadBMovedDivider: View {
    let store: FondationStoreViewModel
    let arrival: MobileThreadBMoveArrival

    var body: some View {
        // [threads-B2] T3 compares environment ids: the source is known when it is this machine or a saved
        // environment; it "arrives" only on another machine. Moved back to its source: "Thread moved from".
        let fromIsCurrent = store.shell?.environment.environmentId == arrival.fromEnvironmentId
        let known = fromIsCurrent || MobileEnvironmentStore.shared.saved.contains { $0.label == arrival.fromLabel }
        let to = store.environmentLabel
        let arrives = !to.isEmpty && !fromIsCurrent
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Rectangle().fill(T3M.border).frame(height: 1)
                Image(systemName: "arrow.up.right").font(.system(size: 11)).foregroundStyle(T3M.muted)
                Text(known && !arrives ? "Thread moved from" : "Thread moved").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3M.muted).fixedSize()
                Rectangle().fill(T3M.border).frame(height: 1)
            }
            HStack(spacing: 6) {
                if known { endpoint(arrival.fromLabel) } else {
                    Text("from another machine").font(.system(size: 12)).foregroundStyle(T3M.muted)
                }
                if arrives {
                    Image(systemName: "arrow.right").font(.system(size: 11)).foregroundStyle(T3M.muted).accessibilityHidden(true)
                    endpoint(to)
                }
            }
        }
        .padding(.top, 12).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func endpoint(_ label: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "desktopcomputer").font(.system(size: 11)).foregroundStyle(T3M.muted)
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.muted).lineLimit(1)
        }
    }
}

extension TimelineBlock {
    /// [threads-B] Last ordinal of the block (the moved-thread divider follows it).
    var lastOrdinalB: UInt64? {
        switch self {
        case .item(let i): return UInt64(i.ordinal)
        case .work(_, let items, _, _), .agents(_, let items): return items.last.map { UInt64($0.ordinal) }
        }
    }
}
