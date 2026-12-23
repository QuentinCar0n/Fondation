package app.fondation.android.ui.thread.rows

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.TimelineActions
import kotlin.math.max
import uniffi.fondation_client_core.PlanPlace
import uniffi.fondation_client_core.PlanStep
import uniffi.fondation_client_core.PlanStepState
import uniffi.fondation_client_core.TimelinePlan

private val Ring = 34.dp

/** The plan of the agent: the step at hand, and all of them once open. Open at first on a tablet. */
@Composable
fun PlanRow(plan: TimelinePlan, actions: TimelineActions) {
    val c = Fondation.colors
    val open = plan.open ?: LocalTablet.current
    val shape = RoundedCornerShape(20.dp)
    val label = stringResource(R.string.plan)
    Column(
        Modifier.fillMaxWidth().clip(shape).background(c.panel.fg.copy(alpha = if (c.dark) 0.065f else 0.025f)).border(1.dp, c.panel.hairline, shape).semantics { contentDescription = label }.testTag("fd.plan.card"),
    ) {
        PlanHeader(plan, open) { actions.setPlanOpen(plan.planId, !open) }
        if (open) plan.steps.forEach { PlanStepRow(it, plan.place) }
    }
}

@Composable
private fun PlanHeader(plan: TimelinePlan, open: Boolean, onToggle: () -> Unit) {
    val c = Fondation.colors
    val total = plan.steps.size
    val current = plan.current?.toInt()
    val position = if (current == null) stringResource(R.string.plan_all_done) else stringResource(R.string.plan_step, current, total)
    val title = if (open) position else plan.currentTitle ?: position
    val note = when {
        plan.place == PlanPlace.CARRIED -> stringResource(R.string.plan_carried)
        current == null -> pluralStringResource(R.plurals.steps, total, total)
        open -> stringResource(R.string.plan_done, plan.done.toInt(), total)
        else -> position
    }
    Row(
        Modifier.fillMaxWidth().foldLine(open, onClick = onToggle).semantics(mergeDescendants = true) { contentDescription = "$title, $note" }.testTag("fd.plan.toggle").heightIn(min = 64.dp).padding(horizontal = 14.dp, vertical = 12.dp),
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        PlanRing(plan.steps, current)
        Column(Modifier.weight(1f), Arrangement.spacedBy(1.dp)) {
            val large = LocalDensity.current.fontScale >= 1.5f
            Text(title, style = Type.dynamic(16), color = c.panel.fg, maxLines = if (open || large) Int.MAX_VALUE else 1, overflow = TextOverflow.Ellipsis)
            Text(note, style = Type.dynamic(13), color = c.panel.textMuted)
        }
        FoldMark(open, 13, down = true)
    }
}

/** One arc per step; the number of the step at hand in the middle, or a check. */
@Composable
private fun PlanRing(steps: List<PlanStep>, current: Int?) {
    val ink = Fondation.colors.panel.fg
    Box(Modifier.size(Ring).clearAndSetSemantics {}, Alignment.Center) {
        Canvas(Modifier.size(Ring)) {
            val width = 2.6.dp.toPx()
            val slot = 360f / max(steps.size, 1)
            val gap = if (steps.size !in 2..12) 0f else 22f
            val inset = width / 2 + 1.dp.toPx()
            steps.forEachIndexed { i, step ->
                val lit = if (step.state == PlanStepState.DONE) 1f else if (i + 1 == current) 0.5f else 0.16f
                drawArc(
                    ink.copy(alpha = lit), -90 + slot * i + gap / 2, max(slot - gap, 2f), false, Offset(inset, inset), Size(size.width - 2 * inset, size.height - 2 * inset),
                    style = Stroke(width, cap = if (gap > 0) StrokeCap.Round else StrokeCap.Butt),
                )
            }
        }
        if (current != null) Text("$current", style = Type.scaled(12, FontWeight.SemiBold).tabular(), color = ink) else Symbol(Sym.Check, 11, tint = ink)
    }
}

@Composable
private fun PlanStepRow(step: PlanStep, place: PlanPlace) {
    val p = Fondation.colors.panel
    val ink = when (step.state) { PlanStepState.ACTIVE -> p.fg; PlanStepState.DONE -> p.textMuted; PlanStepState.PENDING -> p.fgMuted }
    HorizontalDivider(Modifier.padding(start = 26.dp + Ring), color = p.hairline)
    Row(
        Modifier.fillMaxWidth().heightIn(min = 44.dp).padding(horizontal = 14.dp, vertical = 8.dp).semantics(mergeDescendants = true) { contentDescription = step.title; stateDescription = step.spoken },
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(Ring), Alignment.Center) { StepMark(step.state, still = place != PlanPlace.LIVE) }
        Text(step.title, Modifier.weight(1f), style = Type.dynamic(16), color = ink)
    }
}

/** Turning arc for the step at hand, dots when the plan is still, dotted ring to do, check when done. */
@Composable
fun StepMark(state: PlanStepState, still: Boolean, size: Int = 18) {
    val p = Fondation.colors.panel
    when (state) {
        PlanStepState.DONE -> Symbol(Sym.CheckCircle, size, tint = p.textDim)
        PlanStepState.PENDING -> Canvas(Modifier.size(size.dp)) {
            val inset = 0.6.dp.toPx() + 0.55.dp.toPx()
            drawCircle(
                p.textDim, this.size.minDimension / 2 - inset,
                style = Stroke(1.1.dp.toPx(), cap = StrokeCap.Round, pathEffect = PathEffect.dashPathEffect(floatArrayOf(1.6.dp.toPx(), 2.2.dp.toPx()))),
            )
        }
        PlanStepState.ACTIVE -> if (still) Symbol(Sym.MoreCircle, size, tint = p.fg) else SpinnerRing(size)
    }
}

@Composable
private fun SpinnerRing(size: Int) {
    val p = Fondation.colors.panel
    val reduced = LocalMotion.current.reduced
    val angle = if (reduced) null else rememberInfiniteTransition(label = "step")
        .animateFloat(0f, 360f, infiniteRepeatable(tween(1_000, easing = LinearEasing)), label = "step")
    Canvas(Modifier.size(size.dp)) {
        val line = Stroke(1.3.dp.toPx(), cap = StrokeCap.Round)
        val inset = 1.3.dp.toPx()
        drawCircle(p.textDim.copy(alpha = 0.45f), this.size.minDimension / 2 - inset / 2, style = Stroke(1.3.dp.toPx()))
        drawArc(p.fg, angle?.value ?: -90f, 108f, false, Offset(inset / 2, inset / 2), Size(this.size.width - inset, this.size.height - inset), style = line)
    }
}
