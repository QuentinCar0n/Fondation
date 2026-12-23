package app.fondation.android.ui.composer

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.floating
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.FixedColors
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.ComposerCatalog
import uniffi.fondation_client_core.ComposerItemIcon
import uniffi.fondation_client_core.ComposerPullRequest
import uniffi.fondation_client_core.ComposerSources
import uniffi.fondation_client_core.ComposerTrigger
import uniffi.fondation_client_core.ComposerTriggerItem
import uniffi.fondation_client_core.ComposerTriggerKind
import uniffi.fondation_client_core.ProjectPathEntry
import uniffi.fondation_client_core.attachmentLook
import uniffi.fondation_client_core.composerTriggerMessage
import uniffi.fondation_client_core.composerTriggerTexts
import uniffi.fondation_client_core.phoneTriggerItems

/** What a menu knows of the project, read when it is asked for. */
data class TriggerData(val paths: List<ProjectPathEntry> = emptyList(), val catalog: ComposerCatalog? = null, val pulls: List<ComposerPullRequest>? = null, val loading: Boolean = false)

/** Reads what [trigger] lists. The files wait 120 ms for the next letter. */
@Composable
fun rememberTriggerData(trigger: ComposerTrigger?, projectId: String?, machine: MachineCatalog): TriggerData {
    var data by remember(projectId) { mutableStateOf(TriggerData()) }
    LaunchedEffect(trigger?.kind, trigger?.query?.takeIf { trigger.kind == ComposerTriggerKind.MENTION }, projectId) {
        val kind = trigger?.kind ?: return@LaunchedEffect
        val project = projectId ?: return@LaunchedEffect
        data = data.copy(loading = true)
        data = when (kind) {
            ComposerTriggerKind.MENTION -> { delay(120); machine.paths(project, trigger.query)?.let { data.copy(paths = it) } ?: data }
            ComposerTriggerKind.SLASH, ComposerTriggerKind.SKILL -> data.copy(catalog = machine.catalog(project) ?: data.catalog)
            ComposerTriggerKind.PULL_REQUEST -> data.copy(pulls = machine.pullRequests(project) ?: data.pulls)
            ComposerTriggerKind.CODE_LANGUAGE -> data
        }.copy(loading = false)
    }
    return data
}

/** The menu over the composer, for the word being typed. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun TriggerMenu(trigger: ComposerTrigger, data: TriggerData, choices: MachineChoices, skillsInSlash: Boolean, highlighted: String?, onPick: (ComposerTriggerItem) -> Unit, onInstructions: (String) -> Unit, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    val items = rememberTriggerItems(trigger, data, choices, skillsInSlash)
    val shape = RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp)
    val title = composerTriggerTexts(trigger.kind).title
    Column(
        modifier.testTag("fd.composer.menu").padding(horizontal = 12.dp).fillMaxWidth().floating(shape, 16.dp, 0.6f).background(if (c.dark) rgb(0x101010) else rgb(0xF5F5F5), shape)
            .border(1.dp, c.overlay.copy(alpha = if (c.dark) 0.05f else 0f), shape).semantics { isTraversalGroup = true; contentDescription = title },
    ) {
        if (items.isEmpty()) {
            val pulls = trigger.kind == ComposerTriggerKind.PULL_REQUEST && data.pulls == null && !data.loading
            val text = if (pulls) stringResource(R.string.pull_requests_unavailable) else composerTriggerMessage(trigger, data.loading, !data.loading, (data.pulls?.size ?: 0).coerceAtLeast(if (trigger.kind == ComposerTriggerKind.PULL_REQUEST) 1 else 0).toUInt())
            Text(text, Modifier.padding(start = 20.dp, end = 20.dp, top = 14.dp, bottom = 13.dp), style = Type.scaled(12), color = c.muted)
        } else LazyColumn(Modifier.heightIn(max = 288.dp), contentPadding = PaddingValues(8.dp)) {
            items(items, key = { it.id }) { item ->
                item.header?.let { Text(it, Modifier.heightIn(min = 28.dp).padding(horizontal = 8.dp, vertical = 6.dp).semantics { heading() }, style = Type.scaled(12, FontWeight.Medium), color = c.muted) }
                ItemLine(item, trigger.kind, item.id == highlighted, { onPick(item) }, onInstructions)
            }
        }
    }
}

@Composable
fun rememberTriggerItems(trigger: ComposerTrigger, data: TriggerData, choices: MachineChoices, skillsInSlash: Boolean): List<ComposerTriggerItem> = remember(trigger, data, choices.machines, skillsInSlash) {
    phoneTriggerItems(trigger, ComposerSources(data.paths, data.catalog ?: ComposerCatalog(emptyList(), emptyList()), data.pulls.orEmpty(), skillsInSlash), choices.machines)
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ItemLine(item: ComposerTriggerItem, kind: ComposerTriggerKind, highlighted: Boolean, onPick: () -> Unit, onInstructions: (String) -> Unit) {
    val c = Fondation.colors
    var menu by remember { mutableStateOf(false) }
    val spoken = item.titlePrefix + item.title
    Box {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).background(c.overlay.copy(alpha = if (highlighted) 0.06f else 0f))
                .combinedClickable(remember { MutableInteractionSource() }, null, onLongClick = if (item.instructions.isNotEmpty()) ({ menu = true }) else null, onClick = onPick)
                .semantics(mergeDescendants = true) { contentDescription = spoken }.padding(horizontal = 8.dp),
            Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
        ) {
            Glyph(item)
            Text(
                buildAnnotatedString { withStyle(SpanStyle(c.muted)) { append(item.titlePrefix) }; append(item.title) },
                style = Type.scaled(12, FontWeight.Medium), color = c.panel.fg, maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
            Text(item.subtitle, Modifier.weight(1f), style = Type.scaled(12), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (item.sourceLabel.isNotEmpty()) Text(item.sourceLabel, Modifier.background(c.panel.pill, RoundedCornerShape(4.dp)).padding(horizontal = 6.dp, vertical = 2.dp), style = Type.scaled(11, FontWeight.Medium), color = c.muted, maxLines = 1)
        }
        DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
            DropdownMenuItem({ Text(stringResource(R.string.view_instructions), style = Type.dynamic(16), color = c.fg) }, { menu = false; onInstructions(item.instructions) }, leadingIcon = { Symbol(Sym.FileText, 16, tint = c.fg) })
        }
    }
}

@Composable
private fun Glyph(item: ComposerTriggerItem) {
    val c = Fondation.colors
    when (val icon = item.icon) {
        ComposerItemIcon.Nothing -> Unit
        ComposerItemIcon.Folder -> Box(Modifier.size(18.dp), Alignment.Center) { Symbol(Sym.Folder, 14, tint = c.muted) }
        ComposerItemIcon.File -> Box(Modifier.size(18.dp), Alignment.Center) { Symbol(Sym.FileFilled, 13, tint = rgb(remember(item.title) { attachmentLook(item.title, "") }.tint)) }
        is ComposerItemIcon.PullRequest -> {
            val (tint, label) = when (icon.state) {
                "merged" -> rgb(0xA371F7) to R.string.pr_merged
                "closed" -> FixedColors.removed to R.string.pr_closed
                "draft" -> c.muted to R.string.pr_draft
                else -> FixedColors.added to R.string.pr_open
            }
            Box(Modifier.size(18.dp), Alignment.Center) { Symbol(Sym.PullRequest, 13, tint = tint, label = stringResource(label)) }
        }
    }
}
