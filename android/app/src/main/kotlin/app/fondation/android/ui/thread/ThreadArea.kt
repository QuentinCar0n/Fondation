package app.fondation.android.ui.thread

import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.Placeholder
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.shell.ThreadNotFound
import uniffi.fondation_client_core.TimelineKind

/** The thread screen, its timeline and the base rows (THREAD, TL, ITEM). */
val ThreadArea = Area("thread") {
    screen<Route.Thread> { route ->
        val state by navigator.shell.state.collectAsStateWithLifecycle()
        if (route.threadId in state.unavailable) ThreadNotFound(graph)
        else {
            val vm = areaViewModel { ThreadViewModel(it.repository, SavedStateHandle(mapOf(THREAD_ID_KEY to route.threadId))) }
            // The first page of the detail column has the list beside it: nothing to go back to.
            val alone = LocalTablet.current && state.selection == route && state.chats.count { it != Route.ChatsList } == 1
            ThreadScreen(vm, navigator, graph, onBack = if (alone) null else navigator::back)
        }
    }
    screen<Route.McpApp> { Placeholder(stringResource(R.string.title_mcp_app), it) }
    screen<Route.WorktreeSetup> { Placeholder(stringResource(R.string.title_worktree_setup), it) }

    timelineRow("user", matches = { it.kind == TimelineKind.User }) { item, _ -> UserMessageRow(item) }
    timelineRow("assistant", matches = { it.kind == TimelineKind.Assistant }) { item, _ -> AssistantMessageRow(item) }
    timelineRow("tool", matches = { it.kind == TimelineKind.Tool }) { item, _ -> ToolRow(item) }
    timelineRow("approval", matches = { it.kind is TimelineKind.Approval }) { item, actions ->
        ApprovalCard(item, (item.kind as TimelineKind.Approval).pending, item.requestId() in actions.answering, actions::approve)
    }
    timelineRow("question", matches = { it.kind is TimelineKind.Question }) { item, actions ->
        QuestionCard(item, (item.kind as TimelineKind.Question).pending, item.requestId() in actions.answering, actions::answer)
    }
    timelineRow("plain", order = 1000, matches = { true }) { item, _ -> PlainRow(item) }
}
