package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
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
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FondationMark
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.Tone
import app.fondation.android.ui.components.color
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.message.markdown.rememberInlineMarkdown
import app.fondation.android.ui.message.markdown.rememberMessageStyle
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FixedColors
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.AgentRunState
import uniffi.fondation_client_core.TimelineSubagent
import uniffi.fondation_client_core.TimelineSubagentReport
import uniffi.fondation_client_core.agentRunStatus

/** An agent at work: its mark, its title, and one live line under it. Also for the lists of agents. */
@Composable
fun AgentRunRow(title: String, state: AgentRunState, startedAtMs: Long?, endedAtMs: Long?, note: String?, modifier: Modifier = Modifier, trailing: @Composable () -> Unit = {}) {
    val c = Fondation.colors
    val now = rememberNow(1_000L.takeIf { state == AgentRunState.WORKING && startedAtMs != null })
    Row(modifier.fillMaxWidth().padding(vertical = 10.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        Slot18 { AgentMark(state) }
        Column(Modifier.weight(1f), Arrangement.spacedBy(3.dp)) {
            Text(title, style = Type.dynamic(16, FontWeight.Medium), color = c.panel.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Text(
                agentRunStatus(state, startedAtMs, endedAtMs, now, note), style = Type.dynamic(14).tabular(), maxLines = 1, overflow = TextOverflow.Ellipsis,
                color = when (state) { AgentRunState.WAITING -> Tone.NeedsYou.color(); AgentRunState.FAILED -> FixedColors.stop; else -> c.panel.textMuted },
            )
        }
        trailing()
    }
}

@Composable
private fun AgentMark(state: AgentRunState) {
    val dim = Fondation.colors.panel.textDim
    when (state) {
        AgentRunState.WORKING -> FondationMark(18, color = Fondation.colors.panel.textMuted, working = true)
        AgentRunState.WAITING -> Box(Modifier.size(8.dp).background(Tone.NeedsYou.color(), CircleShape))
        AgentRunState.COMPLETED -> Symbol(Sym.Check, 13, tint = dim)
        AgentRunState.FAILED -> Symbol(Sym.Error, 14, tint = FixedColors.stop)
        AgentRunState.STOPPED -> Symbol(Sym.StopCircle, 14, tint = dim)
        AgentRunState.QUEUED, AgentRunState.WAITING_FOR_SLOT -> Symbol(Sym.Clock, 13, tint = dim)
        AgentRunState.PAUSED -> Symbol(Sym.PauseCircle, 14, tint = dim)
        AgentRunState.IDLE -> Canvas(Modifier.size(8.dp)) { drawCircle(dim, style = Stroke(1.2.dp.toPx())) }
    }
}

/** A sub-agent in the thread that started it. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SubagentRow(agent: TimelineSubagent, actions: TimelineActions) {
    val c = Fondation.colors
    val copy = rememberCopy()
    var menu by remember { mutableStateOf(false) }
    val child = agent.childThreadId
    val label = stringResource(R.string.subagent_spoken, agent.title)
    val copied = stringResource(R.string.subagent_reference, agent.title)
    Box {
        AgentRunRow(
            agent.title, agent.state, agent.startedAtMs, agent.endedAtMs, agent.note,
            Modifier.combinedClickable(
                remember { MutableInteractionSource() }, null, onClickLabel = if (child != null) stringResource(R.string.opens_agent) else null,
                onLongClickLabel = stringResource(R.string.more_actions), onLongClick = { menu = true },
            ) { child?.let(actions::openThread) }.agentCard().padding(horizontal = 14.dp).semantics { contentDescription = label },
        ) { if (child != null) Symbol(Sym.Forward, 11, tint = c.panel.textDim) }
        DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
            if (agent.canPromote && child != null) DropdownMenuItem(
                text = { Text(stringResource(R.string.open_as_chat), style = Type.scaled(16), color = c.fg) }, leadingIcon = { Symbol(Sym.OpenOutside, 16, tint = c.fg) }, enabled = actions.canAct,
                onClick = { menu = false; actions.promoteSubagent(child) },
            )
            DropdownMenuItem(text = { Text(stringResource(R.string.copy), style = Type.scaled(16), color = c.fg) }, leadingIcon = { Symbol(Sym.Copy, 16, tint = c.fg) }, onClick = { menu = false; copy(copied) })
        }
    }
}

/** What a sub-agent came back with. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SubagentReportRow(report: TimelineSubagentReport, actions: TimelineActions) {
    val c = Fondation.colors
    val copy = rememberCopy()
    var menu by remember { mutableStateOf(false) }
    val child = report.childThreadId
    val label = stringResource(R.string.report_spoken, report.title, report.outcome, report.summary)
    Box {
        Column(
            Modifier.fillMaxWidth().combinedClickable(remember { MutableInteractionSource() }, null, onClickLabel = if (child != null) stringResource(R.string.opens_agent) else null, onLongClick = { menu = true }) { child?.let(actions::openThread) }
                .agentCard().padding(horizontal = 14.dp, vertical = 12.dp).semantics(mergeDescendants = true) { contentDescription = label }.testTag("fd.subagent.report"),
            Arrangement.spacedBy(6.dp),
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                Slot18 {
                    when {
                        report.failed -> Symbol(Sym.Error, 14, tint = FixedColors.stop)
                        report.outcome == "Stopped" -> Symbol(Sym.StopCircle, 14, tint = c.panel.textDim)
                        else -> Symbol(Sym.CheckCircle, 14, tint = c.panel.textMuted)
                    }
                }
                Text(report.title, Modifier.weight(1f), style = Type.dynamic(16, FontWeight.Medium), color = c.panel.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(report.outcome, style = Type.dynamic(13.5f), color = if (report.failed) FixedColors.stop else c.panel.textMuted)
                if (child != null) Symbol(Sym.Forward, 11, tint = c.panel.textDim)
            }
            if (report.summary.isNotEmpty()) Text(
                rememberInlineMarkdown(report.summary, rememberMessageStyle(15f)), Modifier.padding(start = 28.dp), style = Type.dynamic(15), color = c.panel.textMuted, maxLines = 5, overflow = TextOverflow.Ellipsis,
            )
        }
        DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
            DropdownMenuItem(
                text = { Text(stringResource(R.string.copy_result), style = Type.scaled(16), color = c.fg) }, leadingIcon = { Symbol(Sym.Copy, 16, tint = c.fg) },
                onClick = { menu = false; copy("${report.title} · ${report.outcome}\n${report.summary}") },
            )
        }
    }
}
