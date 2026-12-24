package app.fondation.android.ui.environments

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.SavedMachine
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics

/** The computer of a new chat: choosing one moves the whole app to it. */
@Composable
fun EnvironmentPicker(graph: AppGraph, navigator: Navigator) {
    val book by graph.machines.state.collectAsStateWithLifecycle()
    var open by rememberSaveable { mutableStateOf(emptyList<String>()) }
    var switching by remember { mutableStateOf<String?>(null) }
    val haptics = rememberHaptics()
    val c = Fondation.colors
    fun choose(m: SavedMachine) {
        haptics.play(HapticLevel.Select)
        if (book.isCurrent(m)) return navigator.back()
        switching = m.id
        graph.launch { if (useMachine(m)) navigator.back() else navigator.open(Route.AddComputer(m.label, m.url)); switching = null }
    }
    FondationPage(onBack = navigator::back, title = { PageTitle(stringResource(R.string.env_picker_title)) }) { padding ->
        Box(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding), Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 16.dp, bottom = 32.dp), Arrangement.spacedBy(20.dp)) {
                @Composable fun card(list: List<SavedMachine>) = GroupedCard {
                    list.forEachIndexed { i, m ->
                        if (i > 0) RowSeparator(inset = 0)
                        val expanded = m.id in open
                        PickerRow(m, book.isCurrent(m), book.isConnected(m), expanded, switching, { choose(m) }, { haptics.play(HapticLevel.Select); graph.launch { machines.setPinned(m, !m.pinned) } }) { open = if (expanded) open - m.id else open + m.id }
                        if (expanded) Column(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 16.dp), Arrangement.spacedBy(12.dp)) {
                            SelectionContainer { Text(if (m.hostId == null) m.url else m.via, style = Type.scaled(14), color = c.muted) }
                            if (!book.isConnected(m)) CapsuleButton(stringResource(R.string.env_reconnect_now), { if (book.isCurrent(m)) graph.launch { repository.retryNow() } else choose(m) }, Modifier.fillMaxWidth(), size = 15, readable = true)
                        }
                    }
                }
                @Composable fun section(title: Int, list: List<SavedMachine>) = Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(stringResource(title).uppercase(), Modifier.padding(horizontal = 4.dp), style = Type.scaled(12, FontWeight.Bold), color = c.muted)
                    card(list)
                }
                if (book.pinned.isEmpty()) card(book.saved)
                else { section(R.string.env_pinned, book.pinned); if (book.others.isNotEmpty()) section(R.string.env_others, book.others) }
            }
        }
    }
}

@Composable
private fun PickerRow(m: SavedMachine, current: Boolean, connected: Boolean, expanded: Boolean, switching: String?, onChoose: () -> Unit, onPin: () -> Unit, onExpand: () -> Unit) {
    val c = Fondation.colors
    val status = stringResource(if (connected) R.string.env_connected else if (current) R.string.env_connecting else R.string.env_offline)
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Row(
            Modifier.weight(1f).pressable(onChoose, enabled = switching == null).semantics(mergeDescendants = true) { selected = current }.heightIn(min = 64.dp).padding(horizontal = 16.dp, vertical = 12.dp),
            Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
        ) {
            Box(Modifier.size(24.dp), Alignment.Center) { Symbol(Sym.Computer, 18, tint = c.muted) }
            Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
                Text(m.label, style = Type.scaled(16, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.size(6.dp).background(if (connected) c.emerald else if (current) c.warning else c.tertiary, CircleShape))
                    Text(status, style = Type.scaled(12), color = c.muted, maxLines = 2)
                }
            }
            if (switching == m.id) Spinner(size = 16) else if (current) Symbol(Sym.Check, 15, tint = c.fg)
        }
        SymbolButton(if (m.pinned) Sym.PinFilled else Sym.Pin, stringResource(if (m.pinned) R.string.env_unpin_named else R.string.env_pin_named, m.label), onPin, size = 14, box = 44, tint = if (m.pinned) c.fg else c.muted)
        SymbolButton(if (expanded) Sym.ExpandUp else Sym.ExpandDown, stringResource(if (expanded) R.string.env_hide_details else R.string.env_show_details, m.label), onExpand, size = 13, box = 44, tint = c.muted)
    }
}
