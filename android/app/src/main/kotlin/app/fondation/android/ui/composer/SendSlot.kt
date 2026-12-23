package app.fondation.android.ui.composer

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.text.font.FontWeight
import app.fondation.android.R
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.rows.symbolOf
import uniffi.fondation_client_core.followUpButton

/** What the button at the end of the composer knows. */
data class SendFacts(
    val canOperate: Boolean = true, val working: Boolean = false,
    /** There is something to send, and nothing holds it back. */
    val canSend: Boolean = false,
    val sending: Boolean = false,
    /** Why it cannot leave now: read aloud in place of the name of the button. */
    val blocked: String? = null,
    /** A queued message is being changed. */
    val saving: Boolean = false,
    /** The queue stopped and nothing is written. */
    val resumes: Boolean = false, val resuming: Boolean = false,
    val followUp: String = "auto", val simple: Boolean = true,
)

/** Send, Stop, Queue, Steer or Resume. Nothing for a connection that only reads. */
@Composable
fun SendSlot(facts: SendFacts, onSend: (String?) -> Unit, onStop: () -> Unit, onResume: () -> Unit) {
    if (!facts.canOperate) return
    val c = Fondation.colors
    val haptics = rememberHaptics()
    val send = { mode: String? -> haptics.play(HapticMoment.Send); onSend(mode) }
    val name = facts.blocked ?: stringResource(R.string.send)
    when {
        facts.working && facts.saving -> Disc(Sym.Send, stringResource(R.string.saving_ellipsis), c.control, c.muted, "fd.composer.send", enabled = false) {}
        facts.working && !facts.canSend && facts.blocked == null -> Disc(Sym.Stop, stringResource(R.string.stop_agent), c.dangerSoft, c.danger, "fd.composer.stop") { haptics.play(HapticMoment.Stop); onStop() }
        facts.working -> FollowUpSend(facts, send)
        facts.resumes && !facts.canSend && !facts.sending -> Disc(Sym.Play, stringResource(R.string.resume_thread), c.primary, c.onPrimary, "fd.composer.resume", enabled = !facts.resuming, busy = facts.resuming, size = 14) { onResume() }
        else -> Disc(
            Sym.Send, name, if (facts.canSend || facts.sending) c.primary else c.fg.copy(alpha = 0.08f), if (facts.canSend || facts.sending) c.onPrimary else c.muted.copy(alpha = 0.55f), "fd.composer.send",
            enabled = facts.canSend && !facts.sending, busy = facts.sending,
        ) { send(null) }
    }
}

@Composable
private fun FollowUpSend(facts: SendFacts, onSend: (String?) -> Unit) {
    val c = Fondation.colors
    val button = remember(facts.followUp, facts.simple) { followUpButton(facts.followUp, facts.simple) }
    var open by remember { mutableStateOf(false) }
    val choose = stringResource(R.string.choose_how_to_send)
    Box {
        Disc(
            symbolOf(button.symbol, Sym.Send), facts.blocked ?: button.label, c.primary, c.onPrimary, "fd.composer.send", enabled = facts.canSend && !facts.sending, busy = facts.sending,
            onLongClick = if (button.choices.isEmpty()) null else ({ open = true }), longLabel = choose,
        ) { if (button.mode == null) open = true else onSend(null) }
        DropdownMenu(open, { open = false }, containerColor = c.popover) {
            Text(choose, Modifier.padding(horizontal = 12.dp, vertical = 8.dp), style = Type.dynamic(13), color = c.muted)
            button.choices.forEach { choice ->
                DropdownMenuItem(
                    { Column { Text(choice.title, style = Type.dynamic(16, FontWeight.Medium), color = c.fg); Text(choice.detail, style = Type.dynamic(13), color = c.muted) } },
                    { open = false; onSend(choice.mode) }, leadingIcon = { Box(Modifier.size(20.dp), Alignment.Center) { if (choice.checked) Symbol(Sym.Check, 16, tint = c.fg) } },
                )
            }
        }
    }
}

/** A disc of 36 in a target of 44. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun Disc(symbol: Sym, label: String, fill: Color, ink: Color, tag: String, enabled: Boolean = true, busy: Boolean = false, size: Number = 16, onLongClick: (() -> Unit)? = null, longLabel: String? = null, onClick: () -> Unit) {
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    Box(
        Modifier.testTag(tag).size(44.dp).alpha(if (pressed) 0.7f else 1f).combinedClickable(source, null, enabled, role = Role.Button, onLongClickLabel = longLabel, onLongClick = onLongClick, onClick = onClick).semantics { contentDescription = label },
        Alignment.Center,
    ) { Box(Modifier.size(36.dp).background(fill, CircleShape), Alignment.Center) { if (busy) Spinner(size = 16, color = ink) else Symbol(symbol, size, tint = ink) } }
}
