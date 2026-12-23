package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FixedColors
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.EntryRow
import app.fondation.android.ui.thread.TimelineActions
import uniffi.fondation_client_core.TimelineTheme
import uniffi.fondation_client_core.TimelineWork
import uniffi.fondation_client_core.TimelineWorkStats
import uniffi.fondation_client_core.themeSettings
import uniffi.fondation_client_core.timelineWorkedLabel

/** The work of a turn behind one line: "Worked for 2m 3s", or what it did in words. */
@Composable
fun WorkRow(work: TimelineWork, startedAtMs: Long?, actions: TimelineActions) {
    val c = Fondation.colors
    Column(Modifier.fillMaxWidth()) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Row(
                Modifier.weight(1f).foldLine(work.open, work.hint) { actions.setWorkOpen(work, !work.open) }.padding(vertical = 6.dp),
                Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
            ) {
                Text(workLabel(work, startedAtMs), Modifier.weight(1f, fill = false), style = Type.scaled(13).tabular(), color = c.panel.textMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (work.showsStats) WorkStats(work.stats)
                FoldMark(work.open, 10)
            }
            if (work.hasAgents) LocalAreas.current.foldChip()?.let { chip -> Box(Modifier.widthIn(max = 220.dp)) { chip(work.runId, actions) } }
        }
        if (work.open) {
            val label = stringResource(R.string.tool_calls)
            Row(Modifier.padding(vertical = 4.dp).height(IntrinsicSize.Min).semantics { contentDescription = label }) {
                Box(Modifier.width(1.dp).fillMaxHeight().background(c.panel.divider))
                Column(Modifier.padding(start = 11.dp).weight(1f), Arrangement.spacedBy(8.dp)) { work.entries.forEach { EntryRow(it, actions) } }
            }
        }
    }
}

/** While the turn runs the time moves each second, from the start of the turn. */
@Composable
private fun workLabel(work: TimelineWork, startedAtMs: Long?): String {
    if (!work.running || !work.showsTime || startedAtMs == null) return work.label
    val now = rememberNow(1_000)
    val theme = rememberSetting { themeSettings(state).theme }
    return remember(now, work.durationMs, theme) { timelineWorkedLabel(true, maxOf(work.durationMs, now - startedAtMs), if (theme == "codex") TimelineTheme.CODEX else TimelineTheme.FONDATION) }
}

@Composable
private fun WorkStats(stats: TimelineWorkStats) {
    val dim = Fondation.colors.panel.textDim
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Count(Sym.Terminal, stats.commands, R.plurals.commands, dim)
        Count(Sym.Tools, stats.tools, R.plurals.tools, dim)
        if (stats.files > 0u) {
            val spoken = pluralStringResource(R.plurals.files_changed, stats.files.toInt(), stats.files.toInt(), stats.added.toLong(), stats.removed.toLong())
            Row(Modifier.semantics(mergeDescendants = true) { contentDescription = spoken }, Arrangement.spacedBy(3.dp), Alignment.CenterVertically) {
                Symbol(Sym.File, 10.5f, tint = dim)
                Text("${stats.files}", style = Type.scaled(12).tabular(), color = dim)
                if (stats.added > 0uL) Text("+${stats.added}", style = Type.scaled(12).tabular(), color = FixedColors.added.copy(alpha = 0.9f))
                if (stats.removed > 0uL) Text("\u2212${stats.removed}", style = Type.scaled(12).tabular(), color = FixedColors.removed.copy(alpha = 0.9f))
            }
        }
        Count(Sym.Close, stats.failed, R.plurals.failures, MessageColors.failed.copy(alpha = 0.85f))
    }
}

@Composable
private fun Count(symbol: Sym, n: UInt, words: Int, tint: Color) {
    if (n == 0u) return
    val spoken = pluralStringResource(words, n.toInt(), n.toInt())
    Row(Modifier.semantics(mergeDescendants = true) { contentDescription = spoken }, Arrangement.spacedBy(3.dp), Alignment.CenterVertically) {
        Symbol(symbol, 10.5f, tint = tint)
        Text("$n", style = Type.scaled(12).tabular(), color = tint)
    }
}
