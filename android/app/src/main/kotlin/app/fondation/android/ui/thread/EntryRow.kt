package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.message.web.HtmlVisual
import app.fondation.android.ui.message.web.McpAppFrame
import app.fondation.android.ui.registry.AreaBuilder
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.thread.rows.ApprovalRow
import app.fondation.android.ui.thread.rows.CheckpointRow
import app.fondation.android.ui.thread.rows.CommandRow
import app.fondation.android.ui.thread.rows.CreatedThreadRow
import app.fondation.android.ui.thread.rows.FailureRow
import app.fondation.android.ui.thread.rows.FileChangeRow
import app.fondation.android.ui.thread.rows.FoldedReply
import app.fondation.android.ui.thread.rows.FreshSessionLine
import app.fondation.android.ui.thread.rows.HandoffRow
import app.fondation.android.ui.thread.rows.InterruptedRow
import app.fondation.android.ui.thread.rows.LifecycleLine
import app.fondation.android.ui.thread.rows.NoticeRow
import app.fondation.android.ui.thread.rows.PlanRow
import app.fondation.android.ui.thread.rows.ProposedPlanRow
import app.fondation.android.ui.thread.rows.QuestionRow
import app.fondation.android.ui.thread.rows.ReasoningRow
import app.fondation.android.ui.thread.rows.SecretRow
import app.fondation.android.ui.thread.rows.SubagentReportRow
import app.fondation.android.ui.thread.rows.SubagentRow
import app.fondation.android.ui.thread.rows.ToolRow
import app.fondation.android.ui.thread.rows.UserRow
import app.fondation.android.ui.thread.rows.WaitingCard
import app.fondation.android.ui.thread.rows.WorkRow
import app.fondation.android.ui.thread.rows.WorkflowRow
import app.fondation.android.ui.thread.rows.symbolOf
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineRequestKind
import uniffi.fondation_client_core.TimelineRow
import uniffi.fondation_client_core.TimelineRowContent

/** The rows of the thread area stand here: a card another area draws registers below. */
const val THREAD_ROW_ORDER = 500

/** Draws an item with the first registered row that takes its card. */
@Composable
fun EntryRow(entry: TimelineEntry, actions: TimelineActions) {
    LocalAreas.current.row(entry.card)?.content?.invoke(entry, actions)
}

/** A row of the list that is no reply: an item, a "Worked for" fold, a group of agents. */
@Composable
fun TimelineRowView(row: TimelineRow, runStartedAtMs: Long?, actions: TimelineActions) {
    when (val content = row.content) {
        is TimelineRowContent.Item -> EntryRow(content.entry, actions)
        is TimelineRowContent.Work -> WorkRow(content.work, runStartedAtMs, actions)
        is TimelineRowContent.Agents -> {
            val group = LocalAreas.current.agentsGroup()
            if (group != null) group(content.entries, actions)
            else Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { content.entries.forEach { key(it.itemId) { EntryRow(it, actions) } } }
        }
    }
}

/** Every card of the core has its row. The requests have a plain one, for the approvals area to replace. */
internal fun AreaBuilder.threadRows() {
    fun row(id: String, matches: (TimelineCard) -> Boolean, content: @Composable (TimelineEntry, TimelineActions) -> Unit) = timelineRow(id, THREAD_ROW_ORDER, matches, content)

    row("user", { it is TimelineCard.User }) { e, a -> UserRow(e, (e.card as TimelineCard.User).message, a) }
    row("assistant", { it is TimelineCard.Assistant }) { e, a -> FoldedReply(e, (e.card as TimelineCard.Assistant).reply, a) }
    row("reasoning", { it is TimelineCard.Reasoning }) { e, _ -> ReasoningRow(e, (e.card as TimelineCard.Reasoning).reasoning) }
    row("plan", { it is TimelineCard.Plan }) { e, a -> PlanRow((e.card as TimelineCard.Plan).plan, a) }
    row("command", { it is TimelineCard.Command }) { e, a -> CommandRow(e, (e.card as TimelineCard.Command).command, a) }
    row("file", { it is TimelineCard.FileChange }) { e, a -> (e.card as TimelineCard.FileChange).let { FileChangeRow(e, it.path, it.added, it.removed, a) } }
    row("tool", { it is TimelineCard.Tool }) { e, _ -> ToolRow((e.card as TimelineCard.Tool).line) }
    row("checkpoint", { it is TimelineCard.Checkpoint }) { e, a -> (e.card as TimelineCard.Checkpoint).let { CheckpointRow(it.gitRef, it.added, it.removed, it.rollbackId, a) } }
    row("lifecycle", { it is TimelineCard.Lifecycle }) { e, a ->
        (e.card as TimelineCard.Lifecycle).let { l -> LifecycleLine(symbolOf(l.symbol, Sym.Info), l.label, action = l.action) { l.threadId?.let(a::openThread) } }
    }
    row("handoff", { it is TimelineCard.Handoff }) { e, _ -> HandoffRow((e.card as TimelineCard.Handoff).handoff) }
    row("subagent", { it is TimelineCard.Subagent }) { e, a -> SubagentRow((e.card as TimelineCard.Subagent).agent, a) }
    row("subagent-report", { it is TimelineCard.SubagentReport }) { e, a -> SubagentReportRow((e.card as TimelineCard.SubagentReport).report, a) }
    row("created-thread", { it is TimelineCard.CreatedThread }) { e, a -> CreatedThreadRow((e.card as TimelineCard.CreatedThread).created, a) }
    row("workflow", { it is TimelineCard.Workflow }) { e, a -> WorkflowRow((e.card as TimelineCard.Workflow).workflow, a) }
    row("html", { it is TimelineCard.HtmlVisual }) { e, _ -> (e.card as TimelineCard.HtmlVisual).let { HtmlVisual(it.title, it.html, it.height.toInt().dp) } }
    row("mcp-app", { it is TimelineCard.McpApp }) { e, a -> (e.card as TimelineCard.McpApp).let { McpAppFrame(it.server, it.html, onSend = a::send) } }
    row("fresh-session", { it is TimelineCard.FreshSession }) { _, _ -> FreshSessionLine() }
    row("notice", { it is TimelineCard.Notice }) { e, _ -> NoticeRow(e, (e.card as TimelineCard.Notice).notice) }
    row("interrupted", { it is TimelineCard.RunInterrupted }) { e, a -> (e.card as TimelineCard.RunInterrupted).let { InterruptedRow(it.message, it.canRetry, a) } }
    row("failure", { it is TimelineCard.Failure }) { e, a -> FailureRow(e, (e.card as TimelineCard.Failure).failure, a) }
    row("secret", { it is TimelineCard.Request && it.kind == TimelineRequestKind.SECRET }) { e, a -> SecretRow(e, a) }

    // Plain cards. The approvals area registers its own below 500.
    row("approval", { it is TimelineCard.Request && it.kind == TimelineRequestKind.APPROVAL }) { e, a -> ApprovalRow(e, (e.card as TimelineCard.Request).requestId, a) }
    row("question", { it is TimelineCard.Request && it.kind == TimelineRequestKind.USER_INPUT }) { e, a -> QuestionRow(e, (e.card as TimelineCard.Request).requestId, a) }
    row("proposed-plan", { it is TimelineCard.ProposedPlan }) { e, _ -> ProposedPlanRow((e.card as TimelineCard.ProposedPlan).plan) }
    row("request", { it is TimelineCard.Request }) { _, _ -> WaitingCard(stringResource(R.string.agent_waits)) }
    row("handoff-request", { it is TimelineCard.HandoffRequest }) { e, _ -> WaitingCard((e.card as TimelineCard.HandoffRequest).request.let { it.answer ?: it.reason } ?: stringResource(R.string.agent_waits)) }
    row("link-request", { it is TimelineCard.LinkRequest }) { e, _ -> WaitingCard((e.card as TimelineCard.LinkRequest).request.title) }
    row("mcp-sign-in", { it is TimelineCard.McpSignIn }) { e, _ -> (e.card as TimelineCard.McpSignIn).let { WaitingCard(listOfNotNull(it.server, it.summary).joinToString("\n")) } }
    row("nothing", { it is TimelineCard.Empty }) { _, _ -> }
}
