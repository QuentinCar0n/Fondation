package app.fondation.android.ui.thread

import androidx.compose.animation.Crossfade
import androidx.compose.foundation.background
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
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.R
import app.fondation.android.ui.components.NewChatButton
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.registry.AreaRegistry
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.registry.ThreadMenuSection
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type

/**
 * Name of the thread, and under it the project, else the machine, then the account when the
 * provider has several. [loading]: nothing is known yet, a capsule holds the place.
 */
@Composable
fun ThreadTitle(
    title: String,
    modifier: Modifier = Modifier,
    project: String? = null,
    machine: String? = null,
    account: String? = null,
    working: Boolean = false,
    connected: Boolean = true,
    loading: Boolean = false,
) {
    val c = Fondation.colors
    val loadingText = stringResource(R.string.thread_title_loading)
    val state = if (working) stringResource(R.string.status_working) else if (!connected) stringResource(R.string.reconnecting) else null
    Column(
        modifier.fillMaxWidth().semantics(mergeDescendants = true) { heading(); state?.let { stateDescription = it } },
        Arrangement.spacedBy(2.dp),
    ) {
        if (title.isEmpty() && loading) {
            Box(Modifier.padding(vertical = 4.dp).size(140.dp, 12.dp).background(c.fg.copy(alpha = 0.1f), CircleShape).semantics { contentDescription = loadingText })
        } else {
            Crossfade(title.ifEmpty { stringResource(R.string.new_chat) }, animationSpec = LocalMotion.current.snappy(), label = "title") {
                Text(it, style = Type.scaled(16, FontWeight.SemiBold, tracking = (-0.2f / 16f).em), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        val line = listOfNotNull(project ?: machine, account?.let { "· $it" }).joinToString(" ")
        if (line.isNotEmpty()) {
            Text(line, style = Type.scaled(12, FontWeight.Medium), color = c.fg.copy(alpha = 0.7f), maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** Buttons of the header: one menu and New chat on a phone; terminal, Git and files on a tablet. */
@Composable
fun ThreadScope.ThreadHeaderActions() {
    val areas = LocalAreas.current
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (LocalTablet.current) {
            MenuButton(Sym.Terminal, stringResource(R.string.panel_terminal), listOf(listOf(terminalEntry())))
            val git = entries(areas, ThreadMenuSection.Git)
            if (git.isNotEmpty()) MenuButton(Sym.Branch, stringResource(R.string.git_controls), listOf(git))
            val open = panel.isOpen && panel.surface == PanelSurface.Files
            RoundBarButton(
                if (open) Sym.FolderFilled else Sym.Folder, stringResource(if (open) R.string.close_files else R.string.open_files),
                { panel.toggle(PanelSurface.Files) }, size = 16,
            )
        } else {
            val files = panel.isOpen && panel.surface == PanelSurface.Files
            val panels = listOf(
                ThreadMenuEntry(stringResource(if (files) R.string.close_files else R.string.panel_files), if (files) Sym.FolderFilled else Sym.Folder) { panel.toggle(PanelSurface.Files) },
                terminalEntry(),
            )
            MenuButton(
                Sym.More, stringResource(R.string.thread_actions),
                listOf(
                    entries(areas, ThreadMenuSection.Top), panels + entries(areas, ThreadMenuSection.Panels),
                    entries(areas, ThreadMenuSection.Git), entries(areas, ThreadMenuSection.Bottom),
                ),
                titles = mapOf(2 to stringResource(R.string.git)),
            )
            NewChatButton({ navigator.shell.compose() })
        }
    }
}

@Composable
private fun ThreadScope.terminalEntry() = ThreadMenuEntry(
    stringResource(R.string.new_terminal), Sym.Terminal, stringResource(R.string.new_terminal_detail),
) { panel.open(PanelSurface.Terminal) }

@Composable
private fun ThreadScope.entries(areas: AreaRegistry, section: ThreadMenuSection): List<ThreadMenuEntry> =
    areas.menu(section).flatMap { it.entries(this) }

/** Round button that opens a menu of sections. Empty sections leave no line. */
@Composable
fun MenuButton(symbol: Sym, label: String, sections: List<List<ThreadMenuEntry>>, modifier: Modifier = Modifier, titles: Map<Int, String> = emptyMap()) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    // The choices of an entry take the place of the menu until one is picked.
    var page by remember { mutableStateOf<ThreadMenuEntry?>(null) }
    val close = { open = false; page = null }
    Box(modifier) {
        RoundBarButton(symbol, label, { open = true })
        page?.let { parent ->
            DropdownMenu(open, close, containerColor = c.popover) {
                Text(parent.label, Modifier.padding(horizontal = 12.dp, vertical = 6.dp).semantics { heading() }, style = Type.scaled(12, FontWeight.Medium), color = c.muted)
                parent.choices.forEach { MenuItem(it) { close(); it.run() } }
            }
        }
        DropdownMenu(open && page == null, close, containerColor = c.popover) {
            var first = true
            sections.forEachIndexed { i, entries ->
                if (entries.isEmpty()) return@forEachIndexed
                if (!first) HorizontalDivider(color = c.border)
                first = false
                titles[i]?.let { Text(it, Modifier.padding(horizontal = 12.dp, vertical = 6.dp), style = Type.scaled(12, FontWeight.Medium), color = c.muted) }
                entries.forEach { e -> MenuItem(e) { if (e.choices.isEmpty()) { close(); e.run() } else page = e } }
            }
        }
    }
}

@Composable
private fun MenuItem(e: ThreadMenuEntry, onClick: () -> Unit) {
    val c = Fondation.colors
    val ink = (if (e.destructive) c.danger else c.fg).copy(alpha = if (e.enabled) 1f else 0.45f)
    val on = stringResource(R.string.on)
    val off = stringResource(R.string.off)
    DropdownMenuItem(
        text = {
            Column {
                Text(e.label, style = Type.scaled(16), color = ink)
                e.detail?.let { Text(it, style = Type.scaled(12), color = c.muted) }
            }
        },
        leadingIcon = e.symbol?.let { { Symbol(it, 16, tint = ink) } },
        trailingIcon = when {
            e.choices.isNotEmpty() -> ({ Symbol(Sym.Forward, 12, tint = c.chevron) })
            e.checked == true -> ({ Symbol(Sym.Check, 14, tint = c.primary) })
            else -> null
        },
        modifier = Modifier.semantics { e.checked?.let { stateDescription = if (it) on else off } },
        enabled = e.enabled, onClick = onClick,
    )
}
