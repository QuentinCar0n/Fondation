import FondationKit
import SwiftUI

// Workflows page (T3 _chat.workflows), navigation pieces:
// - a link from an agent thread a workflow started ("Workflow run" in the thread header) that opens the
//   run on its own page, or says "This link does not say which run this is from." when no run lists it;
// - the linked item of a question (key L, "open linked item"): the agent thread that asked, or the issue
//   or pull request the run is about, with "Back to decision" (Esc).

/// Issue or pull request a run is about (`WfSubject`, crates/fondation-remote/src/workflows_labs.rs).
struct WfSubjectDTO: Codable, Hashable {
    let kind: String
    let number: UInt64
    var title: String? = nil
}

/// Link into the Workflows page from an agent thread (`link_origin == "workflow"`).
@MainActor
enum WorkflowLink {
    /// Thread whose run the page must open; taken once by the page.
    private(set) static var pendingThreadId: String?

    static func open(threadId: String) {
        pendingThreadId = threadId
        NotificationCenter.default.post(name: .fondationCommand, object: "workflows")
    }

    static func take() -> String? {
        defer { pendingThreadId = nil }
        return pendingThreadId
    }

    /// Run that started (or asked through) this thread.
    static func run(for threadId: String, in runs: [WfRunDTO]) -> WfRunDTO? {
        runs.first { r in
            (r.beats ?? []).contains { $0.thread_id == threadId } || r.questions.contains { $0.thread_id == threadId }
        }
    }
}

/// "Workflow run" chip in the header of a thread a workflow started (T3 links agent threads to their run).
struct WorkflowThreadLinkChip: View {
    @Environment(\.colorScheme) private var scheme
    let threadId: String

    var body: some View {
        Button { WorkflowLink.open(threadId: threadId) } label: {
            HStack(spacing: 4) {
                Image(systemName: "flowchart").font(.system(size: 10))
                Text("Workflow run").font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(T3.fgMuted(scheme))
            .padding(.horizontal, 7).frame(height: 20)
            .overlay(Capsule().strokeBorder(T3.fg(scheme).opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Open the workflow run that started this thread")
        .accessibilityLabel("Open workflow run")
    }
}

/// Linked item of a waiting question: what the decision is about, with "Back to decision" (Esc).
struct WorkflowLinkedItemPane: View {
    let run: WfRunDTO
    let question: WfQuestionDTO
    let scheme: ColorScheme
    let store: FondationStoreViewModel
    let onBack: () -> Void

    private var thread: ThreadSummary? {
        guard let tid = question.thread_id else { return nil }
        return store.shell?.activeThreads.first { $0.id == tid }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        Text("Back to decision")
                        Text("Esc").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(AU.muted(scheme))
                            .padding(.horizontal, 4).background(RoundedRectangle(cornerRadius: 3).fill(AU.controlBg(scheme)))
                    }
                    .font(.system(size: 12.5))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                Spacer()
                // T3 : le titre de la question n'est répété que s'il diffère du titre du run.
                Text(question.title.trimmingCharacters(in: .whitespaces) == run.workflow.trimmingCharacters(in: .whitespaces)
                     ? "\(question.kind) · \(run.workflow)" : "\(question.kind) · \(question.title)")
                    .font(.system(size: 12)).foregroundStyle(AU.muted(scheme)).lineLimit(1)
            }
            if let tid = question.thread_id {
                Text(thread?.title ?? "Agent thread").font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                if let t = thread {
                    Text(t.runState.isWorking ? "Working" : t.runState.isAwaitingInput ? "Waiting" : T3.relative(t.updatedAtMs))
                        .font(.system(size: 12)).foregroundStyle(AU.muted(scheme))
                }
                Button("Open thread") { Task { await store.loadThread(tid) } }
            } else if let s = run.subject {
                let noun = s.kind == "pull_request" ? "Pull request" : "Issue"
                Text("\(noun) #\(s.number)\(s.title.map { " \($0)" } ?? "")")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(AU.fg(scheme))
                Button(s.kind == "pull_request" ? "Open pull request" : "Open issue") {
                    ActivityRoute.open(s.kind == "pull_request" ? .pullRequest : .issue, s.number)
                    NotificationCenter.default.post(name: .fondationCommand, object: s.kind == "pull_request" ? "pullRequests" : "issues")
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(AU.card(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AU.hairline(scheme)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("The picked question")
    }

    /// The question has something to open (key L).
    static func hasLinkedItem(_ run: WfRunDTO, _ q: WfQuestionDTO) -> Bool {
        q.thread_id != nil || run.subject != nil
    }
}
