package app.fondation.android.ui.composer

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.MessageSendState
import uniffi.fondation_client_core.OutboxMessage
import uniffi.fondation_client_core.collectComposerContexts

/** The messages of this phone the machine does not have yet, at the end of the conversation. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun OutboxBubbles(messages: List<OutboxMessage>, onRetry: (OutboxMessage) -> Unit, onEdit: (OutboxMessage) -> Unit, onDelete: (OutboxMessage) -> Unit) {
    val c = Fondation.colors
    Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(12.dp)) {
        messages.forEach { m ->
            val failed = m.state == MessageSendState.FAILED
            val waits = m.state != MessageSendState.SENDING
            var menu by remember(m.id) { mutableStateOf(false) }
            Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(4.dp), Alignment.End) {
                Box {
                    Column(
                        Modifier.testTag("fd.message.outbox").widthIn(max = 320.dp).alpha(if (waits && !failed) 0.7f else 1f)
                            .combinedClickable(remember { MutableInteractionSource() }, null, enabled = waits, onLongClick = { menu = true }) { if (failed) onRetry(m) else menu = true }
                            .semantics(mergeDescendants = true) { listOfNotNull(m.footnote, m.failure).joinToString(". ").takeIf { it.isNotEmpty() }?.let { stateDescription = it } }
                            .background(c.panel.bubble, RoundedCornerShape(20.dp)).padding(horizontal = 14.dp, vertical = 10.dp),
                        Arrangement.spacedBy(4.dp),
                    ) {
                        val text = remember(m.turn.text) { collectComposerContexts(m.turn.text).rest }
                        if (text.isNotEmpty()) Text(text, style = Type.dynamic(17), color = c.fg)
                        m.turn.attachments.forEach { Text(it.filename, style = Type.dynamic(13), color = c.muted, maxLines = 1) }
                    }
                    DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
                        m.failure?.let { Text(it, Modifier.widthIn(max = 260.dp).padding(horizontal = 12.dp, vertical = 8.dp), style = Type.dynamic(13), color = c.muted) }
                        if (failed) DropdownMenuItem({ Text(stringResource(R.string.retry), style = Type.dynamic(16), color = c.fg) }, { menu = false; onRetry(m) }, leadingIcon = { Symbol(Sym.Refresh, 16, tint = c.fg) })
                        DropdownMenuItem({ Text(stringResource(R.string.edit_pending), style = Type.dynamic(16), color = c.fg) }, { menu = false; onEdit(m) }, leadingIcon = { Symbol(Sym.Edit, 16, tint = c.fg) })
                        DropdownMenuItem({ Text(stringResource(R.string.delete), style = Type.dynamic(16), color = c.danger) }, { menu = false; onDelete(m) }, leadingIcon = { Symbol(Sym.Delete, 16, tint = c.danger) })
                    }
                }
                m.footnote?.let { Text(it, style = Type.scaled(12), color = if (failed) c.danger else c.muted) }
            }
        }
    }
}
