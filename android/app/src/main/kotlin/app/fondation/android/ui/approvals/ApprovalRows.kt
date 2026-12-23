package app.fondation.android.ui.approvals

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.Composable
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.thread.TimelineActions
import app.fondation.android.ui.thread.rows.rememberFromItem
import uniffi.fondation_client_core.ApprovalCard
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.approvalCard
import uniffi.fondation_client_core.approvalCardState

/** An approval of a thread: the card while it waits, then one gray line. */
@Composable
fun ApprovalRequestRow(entry: TimelineEntry, actions: TimelineActions) {
    val card = rememberFromItem(entry, actions) { approvalCard(it, false, true) } ?: return
    if (!card.pending) TraceLine(card.outcome, card.action, card.detail) else PendingApproval(entry, card, actions)
}

@Composable
private fun PendingApproval(entry: TimelineEntry, card: ApprovalCard, actions: TimelineActions) {
    val id = card.requestId
    val status = actions.requests.status(id)
    val live = actions.isLive(entry.runId)
    val state = approvalCardState(id != null, live, actions.canOperate, status.sending)
    val preview = card.previewPath?.takeIf { live }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        ApprovalCardView(
            ApprovalCardContent(
                card.subject, card.summary, card.accessibilityLabel, card.source, card.command, card.details,
                notice = state.notice, footnote = state.footnote, enabled = state.enabled && actions.canAct,
            ),
            onAnswer = { verb, note -> id?.let { actions.requests.approve(it, verb, note) } },
            requestId = id,
            capture = preview?.let { path -> { BotCapture(path, card.previewTarget, actions.requests) } },
        )
        AnswerFailure(status.failure)
    }
}
