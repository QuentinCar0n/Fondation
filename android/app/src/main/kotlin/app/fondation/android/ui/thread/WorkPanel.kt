package app.fondation.android.ui.thread

import androidx.compose.animation.Crossfade
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupProperties
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.EmptyState
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.floating
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.PanelAction
import app.fondation.android.ui.registry.PanelScope
import app.fondation.android.ui.registry.PanelSurface
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.FixedColors
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.isAdvancedMode

/** Actions and subtitle the surface on screen gives to the header. */
private class PanelHeaderHost {
    var actions by mutableStateOf<List<PanelAction>>(emptyList())
    var subtitle by mutableStateOf<String?>(null)
    var owner: Any? = null
}

private class HostedPanelScope(override val thread: ThreadScope, private val host: PanelHeaderHost) : PanelScope {
    @Composable
    override fun Header(actions: List<PanelAction>, subtitle: String?) {
        val owner = remember { Any() }
        SideEffect { host.owner = owner; host.actions = actions; host.subtitle = subtitle }
        // A surface that leaves after the next one came must not clear the header of that one.
        DisposableEffect(owner) {
            onDispose { if (host.owner === owner) { host.owner = null; host.actions = emptyList(); host.subtitle = null } }
        }
    }

    override fun close() = thread.panel.close()
}

/** The work panel: its header and the surface on screen. [docked]: the right column of a tablet. */
@Composable
fun WorkPanel(thread: ThreadScope, docked: Boolean, modifier: Modifier = Modifier) {
    val host = remember { PanelHeaderHost() }
    val areas = LocalAreas.current
    val label = stringResource(if (docked) R.string.inspector else R.string.workspace_panel)
    val panel = thread.panel
    Column(
        modifier.fillMaxSize().background(Fondation.colors.panel.canvas).safeDrawingPadding().semantics { contentDescription = label },
    ) {
        if (docked) DockedHeader(thread, host) else CoverHeader(thread, host)
        Crossfade(panel.surface, Modifier.weight(1f).clipToBounds(), LocalMotion.current.fade(), label = "surface") { surface ->
            Box(Modifier.fillMaxSize()) {
                val content = areas.panel(surface)
                if (content == null) EmptyState(stringResource(surface.title), message = stringResource(R.string.not_built_yet))
                else content(remember(thread) { HostedPanelScope(thread, host) })
            }
        }
    }
}

/** One line on a phone: surface, +, its actions, Close. The actions fold in a menu at large text sizes. */
@Composable
private fun CoverHeader(thread: ThreadScope, host: PanelHeaderHost) {
    val p = Fondation.colors.panel
    val folds = LocalDensity.current.fontScale >= 1.5f
    val panel = thread.panel
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Row(Modifier.weight(1f).horizontalScroll(rememberScrollState()).padding(start = 12.dp, end = 4.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Row(
                Modifier.background(p.pill, CircleShape).heightIn(min = 36.dp).padding(horizontal = 12.dp).semantics(mergeDescendants = true) { heading(); selected = true },
                Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
            ) {
                Symbol(panel.surface.symbol, 14, tint = p.fg)
                Text(stringResource(panel.surface.title), style = Type.scaled(15, FontWeight.Medium), color = p.fg, maxLines = 1)
                host.subtitle?.takeIf { it.isNotEmpty() && !folds }?.let {
                    Text(it, Modifier.widthIn(max = 160.dp), style = Type.scaled(14), color = p.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            SurfaceMenu(panel, 44)
        }
        Row(Modifier.padding(end = 12.dp), Arrangement.spacedBy(8.dp)) {
            if (folds) {
                if (host.actions.isNotEmpty()) MenuButton(Sym.More, stringResource(R.string.more_actions), listOf(host.actions.map { ThreadMenuEntry(it.label, it.symbol, run = it.run) }))
            } else host.actions.forEach { RoundBarButton(it.symbol, it.label, it.run, size = 16, selected = it.selected) }
            RoundBarButton(Sym.Close, stringResource(R.string.close_panel), panel::close, size = 16)
        }
    }
}

/** Header of the right column: surface, +, then maximize, details, terminal drawer and close. */
@Composable
private fun DockedHeader(thread: ThreadScope, host: PanelHeaderHost) {
    val p = Fondation.colors.panel
    val panel = thread.panel
    var details by remember { mutableStateOf(false) }
    val below = with(LocalDensity.current) { androidx.compose.ui.unit.IntOffset(0, 48.dp.roundToPx()) }
    Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(start = 8.dp, end = 13.dp), Arrangement.spacedBy(0.dp), Alignment.CenterVertically) {
        Row(
            Modifier.background(p.pill, Shapes.chip).heightIn(min = 24.dp).padding(horizontal = 6.dp).semantics(mergeDescendants = true) { selected = true },
            Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
        ) {
            Symbol(panel.surface.symbol, 13, tint = p.fg)
            Text(stringResource(panel.surface.title), style = Type.scaled(13, FontWeight.Medium), color = p.fg, maxLines = 1)
        }
        SurfaceMenu(panel, 28)
        Spacer(Modifier.weight(1f))
        host.actions.forEach { SymbolButton(it.symbol, it.label, it.run, active = it.selected) }
        SymbolButton(if (panel.maximized) Sym.Restore else Sym.Maximize, stringResource(if (panel.maximized) R.string.restore_panel else R.string.maximize_panel), { panel.maximized = !panel.maximized }, active = panel.maximized)
        Box {
            SymbolButton(Sym.PanelList, stringResource(R.string.toggle_thread_details), { details = !details }, active = details)
            if (details) Popup(Alignment.TopEnd, below, onDismissRequest = { details = false }, properties = PopupProperties(focusable = true)) { ThreadDetails(thread) { details = false } }
        }
        SymbolButton(Sym.PanelBottom, stringResource(R.string.toggle_terminal_drawer), panel::toggleTerminalDrawer, active = panel.terminalDrawer)
        SymbolButton(Sym.PanelRight, stringResource(R.string.close_inspector), panel::close, active = true)
    }
}

/** "+": the surfaces, the open one checked. */
@Composable
private fun SurfaceMenu(panel: WorkPanelState, box: Int) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    val advanced = rememberSetting { isAdvancedMode(state) }
    Box {
        SymbolButton(Sym.Add, stringResource(R.string.add_panel_surface), { open = true }, box = box)
        DropdownMenu(open, { open = false }, containerColor = c.popover) {
            LocalAreas.current.surfaces(advanced).forEach { s ->
                DropdownMenuItem(
                    text = { Text(stringResource(s.title), style = Type.scaled(16), color = c.fg) },
                    leadingIcon = { Symbol(s.symbol, 16, tint = c.fg) },
                    trailingIcon = if (s == panel.surface) ({ Symbol(Sym.Check, 14, tint = c.primary) }) else null,
                    modifier = Modifier.semantics { selected = s == panel.surface },
                    onClick = { open = false; panel.open(s) },
                )
            }
        }
    }
}

/**
 * Card behind the details button: where the thread runs. "Open in VS Code" needs a call the
 * core does not have yet, and "Add project script" does nothing on the iPad: neither is shown.
 */
@Composable
private fun ThreadDetails(thread: ThreadScope, onClose: () -> Unit) {
    val p = Fondation.colors.panel
    val name = thread.graph.repository.shell.value?.environmentName?.ifBlank { null } ?: stringResource(R.string.this_device)
    val spoken = stringResource(R.string.run_context, name)
    Row(
        Modifier.width(296.dp).floating(Shapes.banner, 16.dp, 0.4f).background(p.card, Shapes.banner).border(1.dp, p.hairline, Shapes.banner)
            .padding(8.dp).height(32.dp).padding(horizontal = 10.dp).semantics(mergeDescendants = true) { contentDescription = spoken },
        Arrangement.spacedBy(10.dp), Alignment.CenterVertically,
    ) {
        Symbol(Sym.Laptop, 14, tint = p.fgMuted)
        Text(name, Modifier.weight(1f), style = Type.scaled(14), color = p.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Symbol(Sym.Folder, 14, tint = p.fgMuted)
    }
}
