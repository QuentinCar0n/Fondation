package app.fondation.android.ui.components

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Shapes

/**
 * What floats over the content (bars, capsules, round buttons): Liquid Glass on iOS, a tonal
 * surface with a hairline here. Content itself (cards, lists) never uses it.
 */
@Composable
fun Modifier.glass(shape: Shape, tint: Color? = null): Modifier {
    val c = Fondation.colors
    val base = (if (c.dark) c.chip else c.popover).copy(alpha = 0.94f)
    val fill = tint?.compositeOver(base) ?: base
    return background(fill, shape).border(Dimens.hairline, c.overlay.copy(alpha = if (c.dark) 0.12f else 0.1f), shape)
}

/** Shadow of a floating element: [elevation] stands for the blur radius of the Apple code. */
fun Modifier.floating(shape: Shape, elevation: Dp, alpha: Float): Modifier =
    shadow(elevation, shape, clip = false, ambientColor = Color.Black.copy(alpha = alpha), spotColor = Color.Black.copy(alpha = alpha))

/** Press of the plain buttons: the content dims and shrinks a little. */
fun Modifier.pressable(
    onClick: () -> Unit,
    label: String? = null,
    enabled: Boolean = true,
    role: Role? = Role.Button,
    pressedScale: Float = 0.96f,
    pressedAlpha: Float = 0.6f,
): Modifier = composed {
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    val reduced = LocalMotion.current.reduced
    val amount by animateFloatAsState(if (pressed) 1f else 0f, tween(120), label = "press")
    graphicsLayer {
        alpha = 1f - (1f - pressedAlpha) * amount
        val scale = if (reduced) 1f else 1f - (1f - pressedScale) * amount
        scaleX = scale
        scaleY = scale
    }.clickable(source, indication = null, enabled = enabled, onClickLabel = label, role = role, onClick = onClick)
}

/** Card of rows on a grouped screen: solid, no shadow. */
@Composable
fun GroupedCard(modifier: Modifier = Modifier, shape: Shape = Shapes.card, content: @Composable ColumnScope.() -> Unit) {
    Column(modifier.fillMaxWidth().clip(shape).background(Fondation.colors.groupedCard), content = content)
}

/** Plain card on a screen. */
@Composable
fun FondationCard(modifier: Modifier = Modifier, padding: Dp = 16.dp, content: @Composable ColumnScope.() -> Unit) {
    val c = Fondation.colors
    Column(
        modifier.fillMaxWidth().clip(Shapes.card).background(c.card).border(1.dp, c.border, Shapes.card).padding(padding),
        content = content,
    )
}

/** Card of the timeline and the panels, in the shared tokens. */
@Composable
fun PanelCard(modifier: Modifier = Modifier, radius: Dp = 12.dp, content: @Composable ColumnScope.() -> Unit) {
    val p = Fondation.colors.panel
    val shape = RoundedCornerShape(radius)
    Column(modifier.fillMaxWidth().clip(shape).background(p.card).border(1.dp, p.hairline, shape), content = content)
}
