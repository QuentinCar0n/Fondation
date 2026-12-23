package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.layout
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.PlanStepState
import uniffi.fondation_client_core.TimelineCreatedThread
import uniffi.fondation_client_core.TimelineWorkflow
import uniffi.fondation_client_core.TimelineWorkflowMember

/** A thread the agent opened. One of another machine opens read only. */
@Composable
fun CreatedThreadRow(created: TimelineCreatedThread, actions: TimelineActions) {
    val c = Fondation.colors
    val word = stringResource(R.string.created_thread)
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Symbol(symbolOf(created.symbol, Sym.NewBubble), 12, tint = c.muted)
        Text(
            buildAnnotatedString { append(word); created.title?.let { append(" · "); withStyle(SpanStyle(c.fg)) { append(it) } } }, Modifier.weight(1f), style = Type.scaled(12, FontWeight.Medium),
            color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        created.threadId?.let { id ->
            LinkButton(
                stringResource(R.string.open_chat), { if (created.environmentId != null) actions.open(Route.LinkedThread(id)) else actions.openThread(id) }, Modifier.semantics { contentDescription = created.accessibilityLabel },
                size = 12, weight = FontWeight.Medium, color = MessageColors.link,
            )
        }
    }
}

/** A workflow that starts: its phases, who works in each, and its script. */
@Composable
fun WorkflowRow(workflow: TimelineWorkflow, actions: TimelineActions) {
    val c = Fondation.colors
    val label = stringResource(R.string.workflow_spoken, workflow.title)
    Column(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 2.dp).semantics { contentDescription = label }, Arrangement.spacedBy(12.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Symbol(Sym.Workflow, 12, Modifier.padding(top = 2.dp), c.muted)
            Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                Text(stringResource(R.string.workflow_started), style = Type.scaled(11, FontWeight.Medium), color = c.muted)
                Text(workflow.title, style = Type.scaled(13, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                workflow.description?.let { Text(it, style = Type.scaled(12), color = c.muted) }
            }
            workflow.agents?.let { Text(it, style = Type.scaled(11).tabular(), color = c.muted) }
        }
        workflow.phases.forEach { phase ->
            val spoken = stringResource(R.string.phase_spoken, phase.title)
            Column(Modifier.semantics { contentDescription = spoken }, Arrangement.spacedBy(2.dp)) {
                Row(Modifier.padding(start = 8.dp, end = 8.dp, bottom = 2.dp), Arrangement.spacedBy(8.dp)) {
                    Text(phase.title, Modifier.weight(1f, fill = false), style = Type.scaled(11, FontWeight.Medium), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(phase.count, style = Type.scaled(11).tabular(), color = c.muted)
                }
                phase.members.forEach { MemberRow(it, actions) }
            }
        }
        if (workflow.members.isNotEmpty()) Column(verticalArrangement = Arrangement.spacedBy(2.dp)) { workflow.members.forEach { MemberRow(it, actions) } }
        if (workflow.script.isNotEmpty()) ScriptBox(workflow.script)
    }
}

@Composable
private fun MemberRow(member: TimelineWorkflowMember, actions: TimelineActions) {
    val c = Fondation.colors
    val child = member.threadId
    val open = stringResource(R.string.open_named, member.title)
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(6.dp))
            .then(if (child != null) Modifier.pressable({ actions.openThread(child) }).semantics { contentDescription = open; stateDescription = member.status } else Modifier.semantics(mergeDescendants = true) {})
            .padding(horizontal = 8.dp, vertical = 6.dp),
        Arrangement.spacedBy(10.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(14.dp), Alignment.Center) {
            when (member.symbol) {
                null -> Spinner(size = 12)
                "checkmark.circle" -> Symbol(Sym.CheckCircle, 12, tint = MessageColors.done)
                "xmark.circle" -> Symbol(Sym.CancelCircle, 12, tint = MessageColors.failed)
                "stop.circle" -> Symbol(Sym.StopCircle, 12, tint = c.muted)
                else -> StepMark(PlanStepState.PENDING, still = true, size = 12)
            }
        }
        Column(Modifier.weight(1f), Arrangement.spacedBy(1.dp)) {
            Text(member.title, style = Type.scaled(12, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            member.detail?.let { Text(it, style = Type.scaled(11), color = if (member.status == "failed") MessageColors.failed else c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis) }
        }
        if (child != null) Symbol(Sym.Forward, 10, tint = c.tertiary)
    }
}

/** The script, cut at 176 dp with a fade when it is taller. */
@Composable
private fun ScriptBox(script: String) {
    val c = Fondation.colors
    var open by rememberSaveable { mutableStateOf(false) }
    var tall by remember { mutableStateOf(false) }
    val state = stringResource(if (open) R.string.expanded_word else R.string.collapsed_word)
    val cut = tall && !open
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).background(c.panel.code)) {
            Box(
                Modifier.clipToBounds().graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
                    .drawWithContent { drawContent(); if (cut) drawRect(Brush.verticalGradient(0.7f to Color.Black, 1f to Color.Transparent), blendMode = BlendMode.DstIn) }
                    .layout { measurable, constraints ->
                        val max = 176.dp.roundToPx()
                        val text = measurable.measure(constraints.copy(minHeight = 0, maxHeight = Constraints.Infinity))
                        if (tall != text.height > max) tall = text.height > max
                        layout(text.width, if (text.height > max && !open) max else text.height) { text.place(0, 0) }
                    },
            ) { SelectionContainer { Text(script, Modifier.fillMaxWidth().padding(10.dp), style = Type.scaled(11.5f, design = FontDesign.Monospaced), color = c.muted) } }
        }
        if (tall) LinkButton(stringResource(if (open) R.string.show_less else R.string.show_full_script), { open = !open }, Modifier.padding(horizontal = 4.dp).semantics { stateDescription = state }, size = 12, weight = FontWeight.Medium, color = c.muted)
    }
}

