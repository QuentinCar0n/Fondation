package app.fondation.android.ui.chats

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.UnsentTask
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.NO_PROJECT_ID
import app.fondation.android.ui.components.ProjectIcon
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type

/** "Unsent", at the head of the list: drafts, and new chats that wait for the machine. */
fun LazyListScope.unsentTasks(tasks: List<UnsentTask>, ctl: ChatsController, swipes: SwipeState, onDiscard: (UnsentTask) -> Unit) {
    if (tasks.isEmpty()) return
    item("unsent") { SectionHeader(stringResource(R.string.unsent)) }
    items(tasks.size, { "u:${tasks[it].key}" }) { i ->
        val t = tasks[i]
        val discard = stringResource(if (t.task == null) R.string.unsent_discard else R.string.chats_delete)
        SwipeRow("u:${t.key}", swipes, emptyList(), listOf(SwipeButton(Sym.Delete, Fondation.colors.danger, "$discard ${t.title}") { onDiscard(t) }), Modifier.animateItem()) { UnsentRow(t, discard, ctl) { onDiscard(t) } }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun UnsentRow(t: UnsentTask, discard: String, ctl: ChatsController, onDiscard: () -> Unit) {
    val c = Fondation.colors
    var menu by remember { mutableStateOf(false) }
    val project = ctl.state.shell?.projects?.firstOrNull { it.id == t.projectId && it.id != NO_PROJECT_ID }
    val hint = stringResource(if (t.task == null) R.string.unsent_draft_hint else R.string.unsent_waits_hint)
    Box {
        Row(
            Modifier.fillMaxWidth().combinedClickable(onClickLabel = hint, onLongClick = { menu = true }) { ctl.openUnsent(t) }
                .semantics(mergeDescendants = true) { contentDescription = t.title; customActions = listOf(CustomAccessibilityAction("$discard ${t.title}") { onDiscard(); true }) }
                .heightIn(min = 48.dp).padding(horizontal = 20.dp, vertical = 10.dp),
            Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
        ) {
            if (project != null) ProjectIcon(project.name, 20.dp, projectId = project.id) else Symbol(Sym.Bubble, 16, tint = c.muted)
            Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                Text(t.title, style = Type.scaled(17, FontWeight.Medium), color = c.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
                t.task?.let { q -> Text(q.refused ?: stringResource(R.string.unsent_waits), style = Type.scaled(12), color = if (q.refused == null) c.tertiary else c.danger) }
            }
            if (t.task == null) Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                Symbol(Sym.NewChat, 13, tint = c.warning)
                Text(stringResource(R.string.unsent_draft), style = Type.scaled(12, FontWeight.Bold), color = c.warning)
            }
        }
        PagedMenu(menu, { menu = false }) { listOf(MenuItem(discard, Sym.Delete, destructive = true, run = onDiscard)) }
    }
}

@Composable
fun DiscardAlert(t: UnsentTask, onDismiss: () -> Unit, onDiscard: () -> Unit) {
    val draft = t.task == null
    FondationAlert(
        stringResource(if (draft) R.string.unsent_discard_title else R.string.unsent_delete_title), stringResource(if (draft) R.string.unsent_discard_detail else R.string.unsent_delete_detail, t.title), onDismiss,
        listOf(AlertButton(stringResource(if (draft) R.string.unsent_discard else R.string.chats_delete), destructive = true, run = onDiscard)), stringResource(R.string.cancel),
    )
}
