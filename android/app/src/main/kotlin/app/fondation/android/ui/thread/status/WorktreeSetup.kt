package app.fondation.android.ui.thread.status

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.SheetSize
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.FixedColors
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.rows.foldLine
import app.fondation.android.ui.thread.rows.rememberNow
import uniffi.fondation_client_core.WorktreeSetup
import uniffi.fondation_client_core.WorktreeStage
import uniffi.fondation_client_core.formatDuration

private val WorktreeSetup.running get() = phase == "running"
private val WorktreeSetup.failed get() = phase == "failed" || stages.any { it.status == "failed" }
/** The agent starts by itself: its stage says nothing to the reader. */
private val WorktreeSetup.shown get() = stages.filter { it.id != "agent" }

/** The folder of a thread being prepared, at the top of the thread. */
@Composable
fun WorktreeSetupCard(setup: WorktreeSetup, onCancel: () -> Unit, onWorkLocally: () -> Unit) {
    var details by rememberSaveable { mutableStateOf(false) }
    var background by rememberSaveable { mutableStateOf(false) }
    var open by rememberSaveable { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(6.dp)) {
        if (setup.setupScriptRunning && setup.phase == "done") Box(Modifier.fillMaxWidth(), Alignment.CenterEnd) { BackgroundChip(setup) { background = true } }
        val summary = setup.summary
        if (summary != null) FoldedSetup(summary, open) { open = !open }
        if (summary == null || open) Card(setup) { details = true }
    }
    if (details || background) SetupSheet(setup, onCancel, onWorkLocally) { details = false; background = false }
}

/** A setup that did not end well: one line, that opens the card. */
@Composable
private fun FoldedSetup(summary: String, open: Boolean, onToggle: () -> Unit) {
    val spoken = stringResource(R.string.show_setup_details, summary)
    Row(
        Modifier.fillMaxWidth().foldLine(open, onClick = onToggle).heightIn(min = 44.dp).semantics(mergeDescendants = true) { contentDescription = spoken }, Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(24.dp), Alignment.Center) { Symbol(Sym.Close, 12, tint = FixedColors.removed) }
        Text(summary, Modifier.clearAndSetSemantics {}, style = Type.scaled(13), color = Fondation.colors.muted)
    }
}

@Composable
private fun BackgroundChip(setup: WorktreeSetup, onOpen: () -> Unit) {
    val name = setup.setupScriptName ?: stringResource(R.string.setup_script)
    val spoken = stringResource(R.string.background_setup_running, name)
    Row(Modifier.heightIn(min = 44.dp).pressable(onOpen).semantics { contentDescription = spoken }.padding(horizontal = 6.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
        Spinner(size = 10)
        Text(stringResource(R.string.background_setup), Modifier.clearAndSetSemantics {}, style = Type.scaled(12), color = Fondation.colors.muted)
    }
}

@Composable
private fun Card(setup: WorktreeSetup, onDetails: () -> Unit) {
    val c = Fondation.colors
    val label = stringResource(R.string.title_worktree_setup)
    val detailsLabel = stringResource(R.string.worktree_setup_details)
    Column(Modifier.fillMaxWidth().padding(vertical = 4.dp).semantics { contentDescription = label }) {
        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).padding(horizontal = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            Text(setup.headline, Modifier.weight(1f), style = Type.scaled(15), color = if (setup.failed) c.danger else c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            elapsed(setup)?.let { Text(it, style = Type.scaled(11).tabular(), color = c.muted) }
            Row(Modifier.heightIn(min = 44.dp).pressable(onDetails).semantics { contentDescription = detailsLabel }.padding(horizontal = 8.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
                if (setup.failed) Symbol(Sym.Error, 12, tint = c.danger)
                Text(stringResource(R.string.details), Modifier.clearAndSetSemantics {}, style = Type.scaled(11), color = c.muted, maxLines = 1)
                Symbol(Sym.Forward, 10, tint = c.chevron)
            }
        }
        HorizontalDivider(color = c.border)
        Column(Modifier.padding(top = 4.dp, bottom = 8.dp)) { setup.shown.forEach { StageRow(it, compact = true) } }
    }
}

@Composable
private fun elapsed(setup: WorktreeSetup): String? {
    val start = setup.startedAtMs ?: return null
    val end = setup.endedAtMs ?: rememberNow(1_000)
    return formatDuration((end - start).coerceAtLeast(0))
}

@Composable
private fun StageRow(stage: WorktreeStage, compact: Boolean) {
    val c = Fondation.colors
    val failed = stage.status == "failed"
    val detail = when (stage.status) { "pending" -> null; "skipped" -> stage.detail ?: stringResource(R.string.stage_skipped); else -> stage.detail }
    val spoken = "${stage.label}, ${stage.status}"
    Row(
        Modifier.fillMaxWidth().heightIn(min = if (compact) 32.dp else 44.dp).alpha(if (stage.status == "pending") 0.4f else 1f).clearAndSetSemantics { contentDescription = spoken },
        Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(24.dp), Alignment.Center) {
            if (stage.status == "running") Spinner(size = 14)
            else Symbol(stageSymbol(stage.status), 13, tint = when (stage.status) { "failed" -> c.danger; "warning" -> c.warning; else -> c.muted })
        }
        Text(stage.label, Modifier.weight(1f), style = Type.scaled(15), color = if (failed) c.danger else c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        detail?.let { Text(it, style = Type.scaled(11), color = c.muted, maxLines = 1) }
    }
}

private fun stageSymbol(status: String): Sym = when (status) {
    "done" -> Sym.Check
    "skipped" -> Sym.Remove
    "failed" -> Sym.Close
    "warning" -> Sym.Warning
    else -> Sym.Ring
}

@Composable
fun SetupSheet(setup: WorktreeSetup, onCancel: () -> Unit, onWorkLocally: () -> Unit, onClose: () -> Unit) {
    val c = Fondation.colors
    FondationSheet(onClose, size = SheetSize.Medium) {
        SheetHeader(stringResource(R.string.title_worktree_setup), trailing = { SymbolButton(Sym.Close, stringResource(R.string.close), onClose, box = 44, tint = c.fg) })
        Column(Modifier.verticalScroll(rememberScrollState()).navigationBarsPadding().padding(start = 20.dp, end = 20.dp, top = 12.dp, bottom = 20.dp)) {
            setup.shown.forEach { stage ->
                StageRow(stage, compact = false)
                if (stage.id == "setup-script" && (stage.status == "running" || stage.status == "failed" || stage.tail.isNotEmpty())) OutputTail(stage.tail, stage.status == "failed")
            }
            if (setup.phase == "failed") setup.error?.let {
                SelectionContainer(Modifier.padding(start = 32.dp, top = 8.dp)) { Text(it, style = Type.scaled(12), color = c.danger) }
            }
            if (setup.running) {
                HorizontalDivider(Modifier.padding(top = 12.dp), color = c.border)
                Row(Modifier.fillMaxWidth().padding(top = 4.dp), Arrangement.spacedBy(16.dp, Alignment.End)) {
                    Pill(stringResource(R.string.cancel_setup), stringResource(R.string.cancel_worktree_setup), c.danger, c.danger.copy(alpha = 0.14f)) { onClose(); onCancel() }
                    Pill(stringResource(R.string.work_locally), null, c.fg, c.groupedCard) { onClose(); onWorkLocally() }
                }
            }
        }
    }
}

@Composable
private fun Pill(text: String, spoken: String?, ink: Color, fill: Color, onClick: () -> Unit) {
    val label = spoken ?: text
    Box(Modifier.heightIn(min = 44.dp).pressable(onClick).semantics { contentDescription = label }.background(fill, CircleShape).padding(horizontal = 24.dp, vertical = 10.dp), Alignment.Center) {
        Text(text, Modifier.clearAndSetSemantics {}, style = Type.scaled(16, FontWeight.Medium), color = ink, maxLines = 1)
    }
}

/** The last four lines of the script, the newest at the bottom. */
@Composable
private fun OutputTail(lines: List<String>, failed: Boolean) {
    val c = Fondation.colors
    val last = lines.takeLast(4)
    val label = stringResource(R.string.setup_script_output)
    val shape = RoundedCornerShape(6.dp)
    SelectionContainer(Modifier.padding(start = 32.dp, bottom = 8.dp)) {
        Column(
            Modifier.fillMaxWidth().testTag("setupOutput").semantics { contentDescription = label }.background(if (failed) c.danger.copy(alpha = 0.1f) else c.card, shape)
                .border(1.dp, if (failed) c.danger.copy(alpha = 0.4f) else c.border, shape).padding(horizontal = 12.dp, vertical = 8.dp),
        ) {
            (List(4 - last.size) { "\u00a0" } + last).forEach {
                Text(it, Modifier.heightIn(min = 20.dp), style = Type.scaled(11, design = FontDesign.Monospaced), color = if (failed) c.danger else c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}
