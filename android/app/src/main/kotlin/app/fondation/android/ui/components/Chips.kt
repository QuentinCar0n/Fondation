package app.fondation.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb

/** Meaning of a pill or a status (`FTone`). The system colors of iOS become the state tokens. */
enum class Tone { Neutral, Accent, Success, Warning, Danger, NeedsYou, Proactive }

@Composable
@ReadOnlyComposable
fun Tone.color(): Color {
    val c = Fondation.colors
    fun pick(light: Long, dark: Long) = rgb(if (c.dark) dark else light)
    return when (this) {
        Tone.Neutral -> c.muted
        Tone.Accent -> c.primary
        Tone.Success -> c.emerald
        Tone.Warning -> c.warning
        Tone.Danger -> c.danger
        Tone.NeedsYou -> pick(0x9C5B00, 0xE0A030)
        Tone.Proactive -> pick(0xBE185D, 0xF472B6)
    }
}

/** Chip of a filter or a choice. [menu] adds the small arrow of a chip that opens a menu. */
@Composable
fun Chip(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    symbol: Sym? = null,
    selected: Boolean = false,
    menu: Boolean = false,
    enabled: Boolean = true,
) {
    val c = Fondation.colors
    val ink = if (selected) c.fg else c.muted
    Row(
        modifier
            .alpha(if (enabled) 1f else 0.5f)
            .pressable(onClick, enabled = enabled)
            .semantics { this.selected = selected }
            .background(if (selected) c.primarySoft else c.groupedCard, CircleShape)
            .heightIn(min = 30.dp).padding(horizontal = 11.dp),
        horizontalArrangement = Arrangement.spacedBy(5.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        symbol?.let { Symbol(it, 12, tint = ink) }
        Text(text, style = Type.scaled(14), color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (menu) Symbol(Sym.ExpandDown, 10, tint = ink)
    }
}

/** Small label in a row ("Beta", a state): a tinted fill, never clickable (`FPill`). */
@Composable
fun Pill(text: String, modifier: Modifier = Modifier, tone: Tone = Tone.Neutral, symbol: Sym? = null) {
    val ink = tone.color()
    Row(
        modifier.background(ink.copy(alpha = if (tone == Tone.Neutral) 0.14f else 0.16f), CircleShape)
            .heightIn(min = Dimens.pillHeight).padding(horizontal = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        symbol?.let { Symbol(it, 10, tint = ink) }
        Text(text, style = Type.status(12, FontWeight.Medium), color = ink, maxLines = 1)
    }
}

/** One status word with its mark, the same everywhere (`FStatusLabel`). */
enum class Status(val symbol: Sym, val tone: Tone, val label: Int) {
    NeedsYou(Sym.Hand, Tone.NeedsYou, app.fondation.android.R.string.status_needs_you),
    Working(Sym.Working, Tone.Neutral, app.fondation.android.R.string.status_working),
    Idle(Sym.Snooze, Tone.Neutral, app.fondation.android.R.string.status_sleeping),
    Paused(Sym.PauseCircle, Tone.Neutral, app.fondation.android.R.string.status_paused),
    Failed(Sym.WarningFilled, Tone.Danger, app.fondation.android.R.string.status_failed),
    Done(Sym.CheckCircle, Tone.Success, app.fondation.android.R.string.status_done),
    Stopped(Sym.StopCircle, Tone.Danger, app.fondation.android.R.string.status_stopped),
}

@Composable
fun StatusLabel(status: Status, modifier: Modifier = Modifier, text: String? = null, size: Number = 12, dot: Boolean = false) {
    val ink = if (status == Status.Working) Fondation.colors.fg else status.tone.color()
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
        if (dot) {
            if (status == Status.NeedsYou) Box(Modifier.size(6.dp).background(ink, CircleShape))
        } else {
            Symbol(status.symbol, size.toFloat() - 1, tint = ink)
        }
        val word = androidx.compose.ui.res.stringResource(status.label)
        Text(
            text ?: word,
            style = Type.status(size, if (status == Status.NeedsYou) FontWeight.SemiBold else FontWeight.Normal),
            color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
    }
}
