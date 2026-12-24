package app.fondation.android.ui.chats

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.glass
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.ChatBulkPlan
import uniffi.fondation_client_core.chatBulkLabel

class BulkActions(
    val settle: () -> Unit, val unsettle: () -> Unit, val wake: () -> Unit, val snooze: () -> List<MenuItem>, val pin: () -> Unit, val unpin: () -> Unit,
    val regenerate: () -> Unit, val markUnread: () -> Unit, val archive: () -> Unit, val delete: () -> Unit, val toggleAll: () -> Unit, val cancel: () -> Unit,
)

/** Actions on the chosen chats. An action that takes a part of them says how many. */
@Composable
fun SelectionBar(plan: ChatBulkPlan, allSelected: Boolean, actions: BulkActions, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val shape = RoundedCornerShape(24.dp)
    fun label(verb: String, ids: List<String>) = chatBulkLabel(verb, ids.size.toUInt(), plan.count)
    Column(modifier.widthIn(max = 560.dp).fillMaxWidth().padding(horizontal = 12.dp).glass(shape).padding(start = 12.dp, end = 12.dp, top = 8.dp, bottom = 12.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            SymbolButton(Sym.Close, stringResource(R.string.chats_cancel_selection), actions.cancel, size = 16, box = 40, tint = c.fg)
            Text(
                if (plan.count == 0u) stringResource(R.string.chats_select_threads) else stringResource(R.string.chats_selected, plan.count.toInt()),
                Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite }, style = Type.scaled(13, FontWeight.SemiBold), color = c.fg, maxLines = 1,
            )
            LinkButton(stringResource(if (allSelected) R.string.chats_deselect_all else R.string.chats_select_all), actions.toggleAll, Modifier.padding(horizontal = 10.dp), size = 13, weight = FontWeight.Medium)
        }
        HorizontalDivider(Modifier.padding(top = 4.dp, bottom = 10.dp), color = c.border)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            val primary = if (plan.primaryIsUnsettle) plan.unsettle else plan.settle
            Pill(
                label(stringResource(if (plan.primaryIsUnsettle) R.string.chats_unsettle else R.string.chats_settle), primary),
                if (plan.primaryIsUnsettle) Sym.Undo else Sym.Check, primary.isNotEmpty(), filled = true, if (plan.primaryIsUnsettle) actions.unsettle else actions.settle,
            )
            if (plan.secondaryIsWake) Pill(label(stringResource(R.string.chats_wake), plan.wake), Sym.Clock, true, filled = false, actions.wake)
            else {
                var open by remember { mutableStateOf(false) }
                Box(Modifier.weight(1f)) {
                    Row { Pill(label(stringResource(R.string.chats_snooze), plan.snooze), Sym.Clock, plan.snooze.isNotEmpty(), filled = false) { open = true } }
                    PagedMenu(open, { open = false }, actions.snooze)
                }
            }
            var more by remember { mutableStateOf(false) }
            val items = moreItems(plan, actions, ::label)
            Box {
                RoundBarButton(Sym.More, stringResource(R.string.more_actions), { more = true }, enabled = plan.count > 0u)
                PagedMenu(more, { more = false }) { items }
            }
        }
    }
}

@Composable
private fun moreItems(plan: ChatBulkPlan, a: BulkActions, label: (String, List<String>) -> String): List<MenuItem> = buildList {
    if (!plan.primaryIsUnsettle && plan.unsettle.isNotEmpty()) add(MenuItem(label(stringResource(R.string.chats_unsettle), plan.unsettle), Sym.Undo, run = a.unsettle))
    if (!plan.secondaryIsWake && plan.wake.isNotEmpty()) add(MenuItem(label(stringResource(R.string.chats_wake), plan.wake), Sym.Clock, run = a.wake))
    if (plan.secondaryIsWake && plan.snooze.isNotEmpty()) add(MenuItem(label(stringResource(R.string.chats_snooze), plan.snooze), Sym.Clock, sub = a.snooze()))
    if (plan.pin.isNotEmpty()) add(MenuItem(label(stringResource(R.string.chats_pin), plan.pin), Sym.Pin, run = a.pin))
    if (plan.unpin.isNotEmpty()) add(MenuItem(label(stringResource(R.string.chats_unpin), plan.unpin), Sym.Unpin, run = a.unpin))
    add(MenuItem(stringResource(R.string.chats_regenerate_titles), Sym.Refresh, run = a.regenerate))
    if (plan.markUnread.isNotEmpty()) add(MenuItem(label(stringResource(R.string.chats_mark_unread), plan.markUnread), Sym.MailUnread, run = a.markUnread))
    if (plan.archive.isNotEmpty()) add(MenuItem(label(stringResource(R.string.chats_archive), plan.archive), Sym.Archive, run = a.archive))
    add(MenuItem(stringResource(R.string.chats_delete), Sym.Delete, destructive = true, run = a.delete))
}

@Composable
private fun RowScope.Pill(text: String, symbol: Sym, enabled: Boolean, filled: Boolean, onClick: () -> Unit) {
    val c = Fondation.colors
    val ink = if (!enabled) c.muted else if (filled) c.onPrimary else c.fg
    val fill = if (!filled) c.screen else if (enabled) c.primary else c.border
    Row(
        Modifier.weight(1f).pressable(onClick, enabled = enabled).background(fill, CircleShape).then(if (filled) Modifier else Modifier.border(1.dp, c.border, CircleShape))
            .heightIn(min = 44.dp).padding(horizontal = 10.dp),
        Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
    ) {
        Symbol(symbol, 13, tint = ink)
        Text(text, style = Type.scaled(13, FontWeight.Medium), color = ink, maxLines = 1)
    }
}

/** What was just done, and 8 seconds to take it back. */
@Composable
fun UndoBar(notice: UndoNotice, simple: Boolean, onUndo: () -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val n = notice.threads.size
    val what = when {
        n == 1 -> stringResource(if (simple) R.string.chats_word_chat else R.string.chats_word_thread)
        else -> stringResource(if (simple) R.string.chats_word_chats else R.string.chats_word_threads, n)
    }
    val text = stringResource(
        when (notice.kind) {
            UndoKind.Settled -> R.string.chats_undo_one_settled
            UndoKind.Snoozed -> R.string.chats_undo_one_snoozed
            UndoKind.Unpinned -> R.string.chats_undo_one_unpinned
            UndoKind.Archived -> R.string.chats_undo_one_archived
        }, what,
    )
    Row(
        modifier.widthIn(max = 560.dp).fillMaxWidth().padding(horizontal = 20.dp).glass(CircleShape).heightIn(min = 48.dp).padding(start = 18.dp, end = 10.dp)
            .semantics { liveRegion = LiveRegionMode.Polite },
        Arrangement.SpaceBetween, Alignment.CenterVertically,
    ) {
        Text(text, Modifier.weight(1f), style = Type.scaled(15), color = c.fg, maxLines = 1)
        LinkButton(stringResource(R.string.chats_undo), onUndo, Modifier.padding(horizontal = 8.dp), size = 15)
    }
}
