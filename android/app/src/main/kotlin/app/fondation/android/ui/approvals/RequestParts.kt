package app.fondation.android.ui.approvals

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Type

/** From this text size on, buttons side by side are one under the other (the accessibility sizes of iOS). */
const val STACK_FONT_SCALE = 1.3f

@Composable
fun stacksControls(): Boolean = LocalDensity.current.fontScale >= STACK_FONT_SCALE

/** Card of a request (`mThreadCard`). */
@Composable
fun RequestCard(modifier: Modifier = Modifier, spacing: Int = 10, fill: Color = RequestColors.card, content: @Composable ColumnScope.() -> Unit) {
    val shape = RoundedCornerShape(20.dp)
    Column(
        modifier.fillMaxWidth().clip(shape).background(fill).border(1.dp, RequestColors.border, shape).padding(16.dp),
        Arrangement.spacedBy(spacing.dp), content = content,
    )
}

enum class RequestTone { Primary, Secondary, Danger, Text }

/** Capsule button of the cards (`MThreadButton`), 44 dp at least. */
@Composable
fun RequestButton(
    label: String, onClick: () -> Unit, modifier: Modifier = Modifier, tone: RequestTone = RequestTone.Secondary, enabled: Boolean = true, fullWidth: Boolean = true,
    busy: Boolean = false, symbol: Sym? = null, description: String? = null, outlined: Boolean = false,
) {
    val ink = if (!enabled) RequestColors.secondaryFg else when (tone) {
        RequestTone.Primary -> Color.White
        RequestTone.Secondary -> RequestColors.fg
        RequestTone.Danger -> RequestColors.dangerFg
        RequestTone.Text -> RequestColors.fg
    }
    val fill = when {
        !enabled -> RequestColors.secondary
        tone == RequestTone.Primary -> RequestColors.primary
        tone == RequestTone.Secondary -> RequestColors.secondary
        tone == RequestTone.Danger -> RequestColors.danger
        else -> Color.Transparent
    }
    Row(
        modifier.then(if (fullWidth) Modifier.fillMaxWidth() else Modifier).heightIn(min = 44.dp).alpha(if (enabled) 1f else 0.5f)
            .pressable(onClick, enabled = enabled && !busy, pressedScale = 1f, pressedAlpha = 0.7f).background(fill, CircleShape)
            .then(if (outlined) Modifier.border(1.dp, RequestColors.border, CircleShape) else Modifier)
            .padding(horizontal = 24.dp, vertical = 6.dp).semantics { description?.let { contentDescription = it } },
        Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
    ) {
        if (busy) Spinner(size = 16, color = ink) else symbol?.let { Symbol(it, 16, tint = ink) }
        Text(label, style = Type.dynamic(16, FontWeight.Medium), color = ink, textAlign = TextAlign.Center)
    }
}

/** A quiet sentence: the request is gone, the connection may only read. */
@Composable
fun RequestNote(text: String, size: Number = 13, color: Color = RequestColors.secondaryFg) = Text(text, style = Type.dynamic(size), color = color)

/** Why an answer did not land, read aloud when it comes. */
@Composable
fun AnswerFailure(text: String?) {
    if (text == null) return
    Row(Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }, Arrangement.spacedBy(6.dp)) {
        Symbol(Sym.Warning, 12, tint = RequestColors.dangerFg)
        Text(text, style = Type.scaled(12), color = RequestColors.dangerFg)
    }
}

/** One choice of a [RequestChoices] box. */
data class RequestChoice(val id: String, val label: String, val detail: String? = null, val enabled: Boolean = true, val symbol: Sym? = null)

/** A title over a rounded box of rows, a check on the picked one. */
@Composable
fun RequestChoices(title: String, choices: List<RequestChoice>, picked: String?, modifier: Modifier = Modifier, enabled: Boolean = true, onPick: (String) -> Unit) {
    Column(modifier.fillMaxWidth(), Arrangement.spacedBy(6.dp)) {
        Text(title, Modifier.semantics { heading() }, style = Type.dynamic(13), color = RequestColors.secondaryFg)
        Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(RequestColors.grouped)) {
            choices.forEachIndexed { i, c ->
                if (i > 0) RequestLine()
                val on = c.id == picked
                val can = enabled && c.enabled
                Row(
                    Modifier.fillMaxWidth().heightIn(min = 44.dp).alpha(if (can) 1f else 0.5f).pressable({ onPick(c.id) }, enabled = can, pressedScale = 1f).semantics { selected = on }
                        .padding(horizontal = 14.dp, vertical = 11.dp),
                    Arrangement.spacedBy(10.dp), Alignment.CenterVertically,
                ) {
                    c.symbol?.let { Symbol(it, 15, tint = RequestColors.secondaryFg) }
                    Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                        Text(c.label, style = Type.dynamic(15), color = RequestColors.fg)
                        c.detail?.let { Text(it, style = Type.dynamic(12), color = RequestColors.secondaryFg) }
                    }
                    Box(Modifier.size(20.dp), Alignment.Center) { if (on) Symbol(Sym.Check, 14, tint = RequestColors.primaryText) }
                }
            }
        }
    }
}

@Composable
fun RequestLine() = Box(Modifier.fillMaxWidth().heightIn(min = 1.dp, max = 1.dp).background(RequestColors.borderSubtle))
