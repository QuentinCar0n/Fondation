package app.fondation.android.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import app.fondation.android.ui.theme.tabular
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.elapsedTimer
import uniffi.fondation_client_core.resolvedWorkingIndicator
import uniffi.fondation_client_core.themeSettings

private val ClaudeOrange = rgb(0xD97857)
private val ClaudeGlow = rgb(0xFFCCAD)
private val ConductorA = rgb(0x7D73FA)
private val ConductorB = rgb(0x45C7DB)
private const val SPARK = "·✢✳✶✻✽✻✶✳✢"
private val Verbs = listOf(
    "Thinking", "Pondering", "Musing", "Cogitating", "Percolating", "Brewing", "Mulling", "Noodling", "Simmering", "Synthesizing",
    "Ruminating", "Marinating", "Conjuring", "Tinkering", "Moseying", "Puttering", "Wrangling", "Crafting", "Spelunking", "Finagling",
    "Hatching", "Ideating",
)

/** Seconds since the composition, 30 times a second at most. Still at 0 under reduced motion. */
@Composable
private fun rememberClock(running: Boolean): Double {
    var t by remember { mutableDoubleStateOf(0.0) }
    LaunchedEffect(running) {
        if (!running) return@LaunchedEffect
        val start = withFrameNanos { it }
        while (true) {
            t = withFrameNanos { (it - start) / 1e9 }
            delay(20)
        }
    }
    return t
}

/** Seconds since [startedAtMs], moving once a second. */
@Composable
private fun rememberElapsed(startedAtMs: Long?): Long? {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(startedAtMs) {
        while (startedAtMs != null) { now = System.currentTimeMillis(); delay(1_000 - now % 1_000) }
    }
    return startedAtMs?.let { ((now - it) / 1_000).coerceAtLeast(0) }
}

/**
 * The live row at the end of a thread while the agent works. The style is the setting "Working
 * indicator" (Auto follows the theme, then the provider), or [style] in a preview.
 */
@Composable
fun WorkingIndicator(
    providerInstanceId: String,
    startedAtMs: Long?,
    modifier: Modifier = Modifier,
    tokens: Long? = null,
    seed: String = "",
    style: String? = null,
    size: Number = 14,
    /** In place of "Working", for the Fondation style: "Running a command". */
    word: String? = null,
) {
    val theme = rememberSetting { themeSettings(state) }
    val resolved = resolvedWorkingIndicator(style ?: theme.workingIndicator, theme.theme, providerInstanceId)
    val reduced = LocalMotion.current.reduced
    val t = rememberClock(!reduced)
    val elapsed = rememberElapsed(startedAtMs)?.let(::elapsedTimer)
    val working = word ?: stringResource(R.string.status_working)
    Row(
        modifier.clearAndSetSemantics { contentDescription = working; elapsed?.let { stateDescription = it } },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        when (resolved) {
            "claude" -> ClaudeRow(t, elapsed, tokens, seed.sumOf { it.code }, size.toFloat(), !reduced)
            "codex" -> CodexRow(t, elapsed, size.toFloat(), !reduced)
            "conductor" -> ConductorRow(t, elapsed, size.toFloat(), !reduced)
            "minimal" -> MinimalRow(t, elapsed, size.toFloat(), !reduced)
            else -> FondationRow(working, t, elapsed, size.toFloat(), !reduced)
        }
    }
}

@Composable
private fun ClaudeRow(t: Double, elapsed: String?, tokens: Long?, seed: Int, size: Float, animated: Boolean) {
    val verb = Verbs[((t / 3.2).toInt() + seed) % Verbs.size]
    val parts = listOfNotNull(elapsed, tokens?.let { "↑ ${if (it < 1000) "$it" else "%.1fk".format(it / 1000.0)} tokens" })
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(16.dp), Alignment.Center) {
            val frame = if (animated) SPARK[(t * 8).toInt() % SPARK.length] else '✻'
            Text("$frame", style = Type.scaled(size + 2, FontWeight.SemiBold, FontDesign.Monospaced), color = ClaudeOrange)
        }
        ShimmerText("$verb…", t, ClaudeOrange.copy(alpha = 0.78f), ClaudeGlow, Type.scaled(size, FontWeight.Medium), 2.0, 0.25f, animated)
        if (parts.isNotEmpty()) {
            Text("(${parts.joinToString(" · ")})", style = Type.scaled(size - 1).tabular(), color = Fondation.colors.tertiary, maxLines = 1)
        }
    }
}

@Composable
private fun CodexRow(t: Double, elapsed: String?, size: Float, animated: Boolean) {
    val c = Fondation.colors
    val mono = Type.scaled(size, FontWeight.SemiBold, FontDesign.Monospaced)
    val breath = if (animated) 0.35 + 0.65 * (0.5 + 0.5 * cos(t * PI * 2 / 1.6)) else 1.0
    Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(16.dp), Alignment.Center) { Text("•", Modifier.alpha(breath.toFloat()), style = mono, color = c.fg) }
        ShimmerText(stringResource(R.string.status_working), t, c.muted, c.fg, mono, 2.2, 0.18f, animated)
        elapsed?.let { Text("($it)", style = Type.scaled(size - 1, design = FontDesign.Monospaced), color = c.tertiary, maxLines = 1) }
    }
}

@Composable
private fun ConductorRow(t: Double, elapsed: String?, size: Float, animated: Boolean) {
    val c = Fondation.colors
    val phase = if (animated) (t % 3.0 / 3.0).toFloat() else 0.25f
    val glow = if (animated) (0.5 + 0.5 * sin(t * 2.1)).toFloat() else 0.6f
    val width = with(LocalDensity.current) { 180.dp.toPx() }
    val ground = Brush.horizontalGradient(
        listOf(ConductorA.copy(alpha = 0.16f), ConductorB.copy(alpha = 0.10f), ConductorA.copy(alpha = 0.16f)), (-1 + phase * 2) * width, phase * 2 * width,
    )
    val edge = Brush.horizontalGradient(
        listOf(ConductorA.copy(alpha = 0.15f + 0.35f * glow), ConductorB.copy(alpha = 0.55f), ConductorA.copy(alpha = 0.15f)),
    )
    Row(
        Modifier.background(ground, CircleShape).border(1.dp, edge, CircleShape).padding(start = 6.dp, end = 11.dp, top = 4.dp, bottom = 4.dp),
        Arrangement.spacedBy(7.dp), Alignment.CenterVertically,
    ) {
        val base = if (animated) t * 2.6 else 0.6
        Canvas(Modifier.size((size + 3).dp)) {
            val s = this.size.width
            drawCircle(Brush.linearGradient(listOf(ConductorA, ConductorB)), s * 0.13f)
            repeat(3) { i ->
                val a = base + i * 2 * PI / 3
                drawCircle(
                    if (i == 0) ConductorB else ConductorA, s * 0.1f,
                    center + Offset((s * 0.34 * cos(a)).toFloat(), (s * 0.34 * sin(a) * 0.9).toFloat()), 0.55f + 0.45f * (3 - i) / 3,
                )
            }
        }
        Text(stringResource(R.string.status_working), style = Type.scaled(size - 0.5f, FontWeight.Medium, FontDesign.Rounded), color = c.fg)
        elapsed?.let { Text(it, style = Type.scaled(size - 1.5f, FontWeight.Medium, FontDesign.Rounded).tabular(), color = c.muted) }
    }
}

@Composable
private fun MinimalRow(t: Double, elapsed: String?, size: Float, animated: Boolean) {
    val c = Fondation.colors
    Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(16.dp), Alignment.Center) {
            Canvas(Modifier.size((size - 2).dp)) {
                val line = Stroke(1.6.dp.toPx(), cap = StrokeCap.Round)
                drawCircle(c.tertiary.copy(alpha = 0.35f), style = line)
                drawArc(c.muted, if (animated) (t * 400 % 360).toFloat() - 90 else -90f, if (animated) 0.28f * 360 else 360f, false, style = line)
            }
        }
        Text(stringResource(R.string.status_working), style = Type.scaled(size - 0.5f), color = c.muted)
        elapsed?.let { Text(it, style = Type.scaled(size - 1.5f).tabular(), color = c.tertiary) }
    }
}

@Composable
private fun FondationRow(word: String, t: Double, elapsed: String?, size: Float, animated: Boolean) {
    val c = Fondation.colors
    Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(16.dp), Alignment.Center) { MarkAt(t, size + 4, c.fg, animated) }
        ShimmerText(word, t, c.muted, c.fg, Type.scaled(size - 0.5f, FontWeight.Medium), 2.4, 0.2f, animated)
        elapsed?.let { Text(it, style = Type.scaled(size - 1.5f).tabular(), color = c.tertiary) }
    }
}

/** Text with a band of light that crosses it every [period] seconds. */
@Composable
private fun ShimmerText(text: String, t: Double, base: Color, highlight: Color, style: TextStyle, period: Double, width: Float, animated: Boolean) {
    if (!animated) {
        Text(text, style = style, color = highlight.copy(alpha = 0.9f), maxLines = 1)
        return
    }
    val measured = rememberTextMeasurer().measure(text, style)
    val w = measured.size.width.toFloat()
    val x = (-0.4 + (t % period / period) * 1.8).toFloat()
    val brush = Brush.horizontalGradient(0f to base, 0.5f to highlight, 1f to base, startX = (x - width) * w, endX = (x + width) * w)
    Text(text, style = style.copy(brush = brush), maxLines = 1)
}

// The mark: two blades of an obelisk split along the spine, in the 100 x 100 space of its SVG.
private val LeftBlade = listOf(48.4f to 9f, 35.5f to 65f, 36.6f to 72.5f, 48.4f to 91f)
private val RightBlade = listOf(51.6f to 9f, 64.5f to 65f, 63.4f to 72.5f, 51.6f to 91f)
private val Facet = listOf(48.4f to 9f, 44.5f to 26f, 48.4f to 30f)

/** The Fondation mark. While [working] its blades turn around the spine, one after the other. */
@Composable
fun FondationMark(size: Number, modifier: Modifier = Modifier, color: Color = Fondation.colors.fg, working: Boolean = false) {
    val animated = working && !LocalMotion.current.reduced
    MarkAt(rememberClock(animated), size.toFloat(), color, animated, modifier)
}

@Composable
private fun MarkAt(t: Double, size: Float, color: Color, animated: Boolean, modifier: Modifier = Modifier) {
    Canvas(modifier.size(size.dp)) {
        val left = if (animated) bladeAngle(t, 0.0) else 0.0
        val right = if (animated) bladeAngle(t, 0.22) else 0.0
        blade(LeftBlade, left, Brush.verticalGradient(listOf(color.copy(alpha = (0.92 * light(left)).toFloat()), color.copy(alpha = (0.5 * light(left)).toFloat()))))
        blade(RightBlade, right, Brush.verticalGradient(listOf(color.copy(alpha = light(right).toFloat()), color.copy(alpha = (0.72 * light(right)).toFloat()))))
        blade(Facet, left, Brush.verticalGradient(listOf(Color.White, Color.White)), (0.5 * light(left)).toFloat())
    }
}

/** One eased turn in 1.25 s, then rest until 2.6 s. */
private fun bladeAngle(t: Double, delay: Double): Double {
    val at = ((t - delay) % 2.6 + 2.6) % 2.6
    val x = (at / 1.25).coerceIn(0.0, 1.0)
    return x * x * x * (x * (x * 6 - 15) + 10) * 360
}

/** Full when the blade faces the viewer, dimmer from the side and from the back. */
private fun light(angle: Double): Double {
    val c = cos(angle * PI / 180)
    return 0.45 + 0.55 * if (c > 0) c else abs(c) * 0.75
}

private fun DrawScope.blade(points: List<Pair<Float, Float>>, angle: Double, brush: Brush, alpha: Float = 1f) {
    val k = minOf(size.width / 29f, size.height / 82f)
    val path = Path().apply {
        points.forEachIndexed { i, (x, y) ->
            val px = center.x + (x - 50f) * k
            val py = center.y + (y - 50f) * k
            if (i == 0) moveTo(px, py) else lineTo(px, py)
        }
        close()
    }
    scale(cos(angle * PI / 180).toFloat(), 1f, center) { drawPath(path, brush, alpha) }
}

/** Dot, pulsing dot or check of a connection state. */
enum class CapsuleTone { Progress, Failure, Success }

/**
 * Connection state above the composer: a mark, one line, an optional time and an optional action.
 * [action] "Retry" reads as "Retry now".
 */
@Composable
fun StatusCapsule(
    tone: CapsuleTone,
    title: String,
    modifier: Modifier = Modifier,
    detail: String? = null,
    action: String? = null,
    onAction: () -> Unit = {},
) {
    val c = Fondation.colors
    val p = c.panel
    val spoken = if (action == stringResource(R.string.retry)) stringResource(R.string.retry_now) else action
    Row(
        modifier.floating(CircleShape, 10.dp, if (c.dark) 0.22f else 0.06f).glass(CircleShape)
            .padding(start = 12.dp, end = if (action == null) 12.dp else 4.dp, top = 4.dp, bottom = 4.dp),
        Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        StatusMark(tone)
        Text(
            title, Modifier.weight(1f, fill = false).padding(vertical = 3.dp), style = Type.scaled(13, FontWeight.Medium),
            color = p.textStrong.copy(alpha = 0.92f), maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.MiddleEllipsis,
        )
        if (!detail.isNullOrEmpty()) Text(detail, style = Type.scaled(13).tabular(), color = p.fgMuted, maxLines = 1)
        action?.let {
            Box(
                Modifier.pressable(onAction, label = spoken).background(p.textStrong.copy(alpha = if (c.dark) 0.10f else 0.07f), CircleShape)
                    .padding(horizontal = 12.dp, vertical = 4.dp),
                Alignment.Center,
            ) { Text(it, style = Type.scaled(13, FontWeight.SemiBold), color = p.textStrong) }
        }
    }
}

@Composable
fun StatusMark(tone: CapsuleTone, modifier: Modifier = Modifier) {
    val dark = Fondation.colors.dark
    fun pick(light: Long, darkValue: Long) = rgb(if (dark) darkValue else light)
    val color = when (tone) {
        CapsuleTone.Progress -> pick(0xD97706, 0xFFB020)
        CapsuleTone.Failure -> pick(0xDC2626, 0xFF6467)
        CapsuleTone.Success -> pick(0x16A34A, 0x4ADE80)
    }
    val pulses = tone == CapsuleTone.Progress && !LocalMotion.current.reduced
    val t = rememberClock(pulses)
    Box(modifier.size(14.dp), Alignment.Center) {
        if (tone == CapsuleTone.Success) Symbol(app.fondation.android.ui.symbols.Sym.CheckCircleFilled, 12, tint = color)
        else Canvas(Modifier.size(14.dp)) {
            if (pulses) {
                val p = (t % 1.4 / 1.4).toFloat()
                drawCircle(color.copy(alpha = 0.45f * (1 - p)), 7.dp.toPx() * (0.43f + 0.57f * p))
            }
            drawCircle(color, 3.dp.toPx())
        }
    }
}
