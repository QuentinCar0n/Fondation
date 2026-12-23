package app.fondation.android.ui.message.markdown

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Fill
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.sin
import uniffi.fondation_client_core.MermaidDiagram
import uniffi.fondation_client_core.MermaidEdge
import uniffi.fondation_client_core.MermaidNode
import uniffi.fondation_client_core.MermaidResult
import uniffi.fondation_client_core.MermaidShape
import uniffi.fondation_client_core.mermaidDiagram

/** ```` ```mermaid ````: the flowchart drawn here (the core lays it out), its source behind a button. */
@Composable
internal fun MermaidBlock(code: String, style: MessageStyle) {
    var showCode by rememberSaveable { mutableStateOf(false) }
    var attempt by remember { mutableIntStateOf(0) }
    val result = remember(code, attempt) { mermaidDiagram(code) }
    var zoomed by rememberSaveable { mutableStateOf(false) }
    CodeBox(
        8.dp,
        header = {
            Text(stringResource(R.string.mermaid), Modifier.weight(1f), style = Type.scaled(10.5f, design = app.fondation.android.ui.theme.FontDesign.Monospaced), color = Fondation.colors.tertiary)
            HeaderButton(if (showCode) Sym.Workflow else Sym.Code, stringResource(if (showCode) R.string.show_diagram else R.string.show_code)) { showCode = !showCode }
            // No check here, as on the iPhone.
            CopyButton(code, stringResource(R.string.copy_code), feedback = false)
        },
    ) {
        when {
            showCode -> PlainCode(code, style)
            result is MermaidResult.Diagram -> {
                val label = stringResource(R.string.mermaid_diagram)
                val hint = stringResource(R.string.mermaid_open)
                Box(
                    Modifier.fillMaxWidth().clickable(remember { MutableInteractionSource() }, null) { zoomed = true }
                        .clearAndSetSemantics { contentDescription = label; role = Role.Button; onClick(hint) { zoomed = true; true } },
                    Alignment.Center,
                ) { Box(Modifier.horizontalScroll(rememberScrollState()).padding(12.dp)) { Diagram(result.diagram) } }
            }
            result is MermaidResult.Failed -> Row(Modifier.padding(horizontal = 12.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
                Text(stringResource(R.string.mermaid_failed, result.reason), Modifier.weight(1f), style = Type.scaled(12), color = Fondation.colors.muted)
                LinkButton(stringResource(R.string.retry), { attempt++ }, size = 13)
            }
        }
    }
    if (zoomed && result is MermaidResult.Diagram) DiagramSheet(result.diagram) { zoomed = false }
}

/** The points of the core, one dp each; the text does not follow the text size, as in the Apple drawing. */
@Composable
internal fun Diagram(diagram: MermaidDiagram, zoom: Float = 1f, modifier: Modifier = Modifier) {
    val dark = Fondation.colors.dark
    fun gray(d: Float, l: Float) = (if (dark) d else l).let { Color(it, it, it) }
    val ink = gray(0.86f, 0.15f)
    val stroke = gray(0.45f, 0.55f)
    val fill = gray(0.12f, 0.97f)
    val density = LocalDensity.current
    val measurer = rememberTextMeasurer()
    val fixed = remember(density) { Density(density.density, 1f) }
    Canvas(modifier.size((diagram.width * zoom).dp, (diagram.height * zoom).dp)) {
        scale(zoom, zoom, Offset.Zero) {
            diagram.edges.forEach { edge(it, stroke, ink, measurer, fixed) }
            diagram.nodes.forEach { node(it, fill, stroke, ink, measurer, fixed) }
        }
    }
}

private fun DrawScope.at(x: Double, y: Double) = Offset(x.toFloat() * density, y.toFloat() * density)

private fun DrawScope.edge(e: MermaidEdge, stroke: Color, ink: Color, measurer: TextMeasurer, fixed: Density) {
    val a = at(e.x1, e.y1)
    val b = at(e.x2, e.y2)
    val curve = e.curve
    val path = Path().apply {
        moveTo(a.x, a.y)
        if (curve != null) { val c1 = at(curve.x1, curve.y1); val c2 = at(curve.x2, curve.y2); cubicTo(c1.x, c1.y, c2.x, c2.y, b.x, b.y) } else lineTo(b.x, b.y)
    }
    drawPath(path, stroke, style = Stroke(1.3f * density, pathEffect = if (e.dashed) PathEffect.dashPathEffect(floatArrayOf(4 * density, 3 * density)) else null))
    if (e.arrow) {
        val from = curve?.let { at(it.x2, it.y2) } ?: a
        val angle = atan2(b.y - from.y, b.x - from.x)
        val head = 8 * density
        drawPath(
            Path().apply {
                moveTo(b.x, b.y)
                lineTo(b.x - head * cos(angle - 0.4f), b.y - head * sin(angle - 0.4f))
                lineTo(b.x - head * cos(angle + 0.4f), b.y - head * sin(angle + 0.4f))
                close()
            },
            stroke, style = Fill,
        )
    }
    e.label?.takeIf { it.isNotEmpty() }?.let {
        val text = measurer.measure(it, TextStyle(fontSize = 10.5.sp, color = ink), density = fixed)
        val middle = at(e.labelX, e.labelY)
        drawText(text, topLeft = Offset(middle.x - text.size.width / 2f, middle.y - text.size.height / 2f))
    }
}

private fun DrawScope.node(n: MermaidNode, fill: Color, stroke: Color, ink: Color, measurer: TextMeasurer, fixed: Density) {
    val origin = at(n.x, n.y)
    val size = Size(n.width.toFloat() * density, n.height.toFloat() * density)
    val line = Stroke(1.2f * density)
    when (n.shape) {
        MermaidShape.RECT, MermaidShape.ROUND -> {
            val radius = CornerRadius(if (n.shape == MermaidShape.RECT) 4 * density else size.height / 2)
            drawRoundRect(fill, origin, size, radius)
            drawRoundRect(stroke, origin, size, radius, line)
        }
        MermaidShape.CIRCLE -> { drawOval(fill, origin, size); drawOval(stroke, origin, size, style = line) }
        MermaidShape.DIAMOND -> {
            val path = Path().apply {
                moveTo(origin.x + size.width / 2, origin.y); lineTo(origin.x + size.width, origin.y + size.height / 2)
                lineTo(origin.x + size.width / 2, origin.y + size.height); lineTo(origin.x, origin.y + size.height / 2); close()
            }
            drawPath(path, fill)
            drawPath(path, stroke, style = line)
        }
    }
    val pad = 6 * density
    val text = measurer.measure(
        n.label, TextStyle(fontSize = 11.5.sp, color = ink, textAlign = TextAlign.Center), TextOverflow.Ellipsis, maxLines = 2,
        constraints = Constraints(maxWidth = (size.width - 2 * pad).toInt().coerceAtLeast(1)), density = fixed,
    )
    drawText(text, topLeft = Offset(origin.x + (size.width - text.size.width) / 2, origin.y + (size.height - text.size.height) / 2))
}
