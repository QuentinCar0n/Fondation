package app.fondation.android.ui.approvals

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.ThreadSlot
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.RequestAction
import uniffi.fondation_client_core.TimelineCard
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineRequestKind
import uniffi.fondation_client_core.requestCall
import uniffi.fondation_client_core.requestFailure

/** Below the plain rows of the thread area, which stand at 500. */
private const val ORDER = 100

/** Approvals, questions, plans, sign-in requests (APPR). */
val ApprovalsArea = Area("approvals") {
    fun request(id: String, kind: TimelineRequestKind, content: @Composable (TimelineEntry, TimelineActions) -> Unit) =
        timelineRow(id, ORDER, { it is TimelineCard.Request && it.kind == kind }, content)

    request("approval-card", TimelineRequestKind.APPROVAL) { e, a -> ApprovalRequestRow(e, a) }
    request("question-card", TimelineRequestKind.USER_INPUT) { e, a -> QuestionRequestRow(e, a) }
    request("feedback-card", TimelineRequestKind.FEEDBACK) { e, a -> FeedbackRow(e, a) }
    timelineRow("plan-card", ORDER, { it is TimelineCard.ProposedPlan }) { e, a -> ProposedPlanCard(e, (e.card as TimelineCard.ProposedPlan).plan, a) }
    timelineRow("handoff-card", ORDER, { it is TimelineCard.HandoffRequest }) { e, a -> HandoffRequestCard(e, (e.card as TimelineCard.HandoffRequest).request, a) }
    timelineRow("link-card", ORDER, { it is TimelineCard.LinkRequest }) { e, a -> LinkRequestCard(e, (e.card as TimelineCard.LinkRequest).request, a) }
    timelineRow("mcp-row", ORDER, { it is TimelineCard.McpSignIn }) { e, a -> (e.card as TimelineCard.McpSignIn).let { McpSignInRow(it.server, it.summary, a) } }

    threadSlot(ThreadSlot.AboveComposer, "child-requests", order = 400) { ChildRequestStrip() }

    screen<Route.McpSignIn> { route -> McpSignInSheet(route.requestId, remember { McpSignIns(graph.daemon) }, navigator::back) }
    screen<Route.LinkRequest> { route ->
        val items by remember { graph.repository.timeline(route.threadId) }.collectAsStateWithLifecycle(emptyList())
        val url = items.firstNotNullOfOrNull { i -> i.details?.takeIf { it.requestId == route.requestId } }?.url?.ifBlank { null }
        val peers = remember { LinkMachines(graph.daemon) }
        val does = remember {
            LinkSheetActions(peers::linked, { code, address, access, onCode -> peers.link(code, address, access, onCode) }) {
                val call = requestCall(route.threadId, RequestAction.Link(route.requestId, true), "")
                val answer = graph.daemon.post(call.path, call.body).getOrNull()
                requestFailure((answer?.status ?: 0).toUShort(), answer?.body.orEmpty())
            }
        }
        LinkRequestSheet(url, emptyList(), does, navigator::back)
    }
}
