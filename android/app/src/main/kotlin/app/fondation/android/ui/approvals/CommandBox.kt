package app.fondation.android.ui.approvals

import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.R
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.color
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import java.text.NumberFormat
import uniffi.fondation_client_core.approvalCutNotice
import uniffi.fondation_client_core.approvalTarget

/** Lines shown before "Show all". */
private const val FOLDED_LINES = 4

/**
 * The command or the path of a card. A long one shows its first lines; opened, it scrolls in its
 * box, and past the limit of the core its middle is left out with a line that says so.
 */
@Composable
fun CommandBox(text: String, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val target = remember(text) { approvalTarget(text) }
    var open by rememberSaveable { mutableStateOf(false) }
    val motion = if (LocalMotion.current.reduced) Modifier else Modifier.animateContentSize(tween(180))
    Column(
        modifier.fillMaxWidth().background(c.overlay.copy(alpha = if (c.dark) 0.07f else 0.045f), RoundedCornerShape(10.dp)).then(motion).padding(horizontal = 12.dp, vertical = 10.dp),
        Arrangement.spacedBy(6.dp),
    ) {
        when {
            !target.folds -> Mono(target.head)
            // Only what four lines can show is laid out: the text may be 96 000 characters long.
            !open -> Mono(remember(target) { target.head.take(2_000) }, FOLDED_LINES)
            else -> {
                Scrolling(target.head, fromEnd = false)
                if (target.hidden > 0uL) {
                    Text(approvalCutNotice(target.hidden, NumberFormat.getIntegerInstance().format(target.hidden.toLong())), style = Type.dynamic(13), color = Tone.NeedsYou.color())
                    Scrolling(target.tail, fromEnd = true)
                }
            }
        }
        if (target.folds) Box(
            // A target of 44 dp around a quiet line, without its height in the box.
            Modifier.layout { measurable, constraints ->
                val placeable = measurable.measure(constraints)
                val over = 10.dp.roundToPx()
                layout(placeable.width, (placeable.height - 2 * over).coerceAtLeast(0)) { placeable.place(0, -over) }
            }.heightIn(min = 44.dp).pressable({ open = !open }, label = stringResource(if (open) R.string.shows_first_lines else R.string.shows_full_text)), Alignment.CenterStart,
        ) { Text(stringResource(if (open) R.string.show_less else R.string.show_all), style = Type.dynamic(13, FontWeight.Medium), color = c.panel.fgMuted) }
    }
}

@Composable
private fun Mono(text: String, lines: Int = Int.MAX_VALUE) = SelectionContainer {
    Text(text, style = Type.dynamic(13, design = FontDesign.Monospaced).copy(lineHeight = 1.4.em), color = Fondation.colors.panel.fg, maxLines = lines, overflow = TextOverflow.Ellipsis)
}

@Composable
private fun Scrolling(text: String, fromEnd: Boolean) {
    val scroll = rememberScrollState()
    if (fromEnd) LaunchedEffect(scroll.maxValue) { scroll.scrollTo(scroll.maxValue) }
    Box(Modifier.heightIn(max = 220.dp).verticalScroll(scroll)) { Mono(text) }
}
