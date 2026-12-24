package app.fondation.android.ui.environments

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.SavedMachine
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.chats.PagedMenu
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.isAdvancedMode

/** "Computers": the ones saved on this phone, the ones of the account, and the app of the one in use. */
@Composable
fun ComputersScreen(graph: AppGraph, viewModel: ComputersViewModel, navigator: Navigator, onBack: (() -> Unit)?) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val account by graph.account.state.collectAsStateWithLifecycle()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val advanced = rememberSetting { isAdvancedMode(this.state) }
    var expanded by rememberSaveable { mutableStateOf<String?>(null) }
    var removing by remember { mutableStateOf<SavedMachine?>(null) }
    LaunchedEffect(viewModel, lifecycle) { lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { viewModel.follow() } }
    LaunchedEffect(Unit) { if (account.signedIn) graph.account.reload(quiet = true) }
    val add = { navigator.open(Route.AddComputer()) }
    FondationPage(
        onBack = onBack, title = { PageTitle(stringResource(R.string.title_computers)) },
        actions = {
            if (account.signedIn) RoundBarButton(Sym.Refresh, stringResource(R.string.env_refresh), { if (!account.busy) graph.account.launch { reload() } })
            RoundBarButton(Sym.Add, stringResource(R.string.title_add_computer), add)
        },
    ) { padding ->
        Box(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding), Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 36.dp), Arrangement.spacedBy(20.dp)) {
                book.error?.let { Text(it, Modifier.padding(horizontal = 7.dp), style = Type.scaled(13), color = Fondation.colors.danger) }
                @Composable fun card(list: List<SavedMachine>) = MachineCard(list, graph, viewModel, state.trouble, expanded, { expanded = if (expanded == it.id) null else it.id }, { removing = it }, navigator)
                if (book.pinned.isNotEmpty()) Group(stringResource(R.string.env_pinned)) { card(book.pinned) }
                if (book.saved.isEmpty()) NoComputer(add)
                else if (book.others.isNotEmpty()) Group(stringResource(R.string.env_others).takeIf { book.pinned.isNotEmpty() }) { card(book.others) }
                if (advanced && book.chosen != null) HostSection(viewModel.host, book.current?.label.orEmpty(), book.connected)
                ConnectSection(graph, navigator)
                if (advanced && book.connected && state.linked.isNotEmpty()) LinkedSection(state.linked, book.current?.label.orEmpty()) { navigator.open(Route.AddComputer(it.name, it.address)) }
            }
        }
    }
    removing?.let { m ->
        FondationAlert(
            stringResource(R.string.env_remove_title), stringResource(R.string.env_remove_detail, m.label), { removing = null },
            listOf(AlertButton(stringResource(R.string.env_remove_action), destructive = true) { graph.launch { removeMachine(m) } }), stringResource(R.string.cancel),
        )
    }
}

@Composable
private fun Group(title: String?, content: @Composable () -> Unit) = Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
    title?.let { SmallHeading(it) }
    content()
}

@Composable
internal fun SmallHeading(text: String) = Text(text, Modifier.padding(horizontal = 16.dp).semantics { heading() }, style = Type.dynamic(13, FontWeight.Medium), color = Fondation.colors.muted)

@Composable
private fun NoComputer(onAdd: () -> Unit) {
    val c = Fondation.colors
    GroupedCard {
        Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 32.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
            Box(Modifier.size(48.dp).background(c.chip, RoundedCornerShape(16.dp)), Alignment.Center) { Symbol(Sym.Workflow, 20, tint = c.muted) }
            Text(stringResource(R.string.env_empty), style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
            CapsuleButton(stringResource(R.string.title_add_computer), onAdd, readable = true)
        }
    }
}

@Composable
private fun MachineCard(
    list: List<SavedMachine>, graph: AppGraph, viewModel: ComputersViewModel, trouble: Trouble?, expanded: String?, onToggle: (SavedMachine) -> Unit, onRemove: (SavedMachine) -> Unit, navigator: Navigator,
) = GroupedCard {
    list.forEachIndexed { i, m ->
        if (i > 0) RowSeparator(inset = 35)
        androidx.compose.runtime.key(m.id) { MachineRow(m, graph, viewModel, trouble?.takeIf { it.machineId == m.id }, expanded == m.id, { onToggle(m) }, { onRemove(m) }, navigator) }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun MachineRow(m: SavedMachine, graph: AppGraph, viewModel: ComputersViewModel, trouble: Trouble?, expanded: Boolean, onToggle: () -> Unit, onRemove: () -> Unit, navigator: Navigator) {
    val c = Fondation.colors
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val account by graph.account.state.collectAsStateWithLifecycle()
    val active = book.isCurrent(m)
    val connected = book.isConnected(m)
    var menu by remember { mutableStateOf(false) }
    val status = stringResource(if (!active) R.string.env_off else if (connected) R.string.env_connected else R.string.env_connecting)
    val subtitle = if (m.hostId != null && account.loaded && !account.signedIn) stringResource(R.string.env_sign_in_to_connect) else "$status · ${m.via}"
    val spoken = stringResource(if (expanded) R.string.env_collapse else R.string.env_expand, m.label)
    // A computer this phone has no token for is paired first.
    val use: () -> Unit = { graph.launch { if (!useMachine(m)) navigator.open(Route.AddComputer(m.label, m.url)) } }
    val reconnect: () -> Unit = { graph.launch { repository.retryNow() } }
    Column {
        Box {
            Row(
                Modifier.fillMaxWidth().combinedClickable(onLongClick = { menu = true }, onClick = onToggle)
                    .semantics(mergeDescendants = true) { contentDescription = spoken; stateDescription = status }.heightIn(min = 56.dp).padding(horizontal = 16.dp, vertical = 9.dp),
                Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
            ) {
                Box(Modifier.size(7.dp).background(if (connected) c.emerald else if (active) c.warning else c.tertiary, CircleShape))
                Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(m.label, Modifier.weight(1f, fill = false), style = Type.scaled(16, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (m.pinned) Symbol(Sym.PinFilled, 10, tint = c.muted)
                    }
                    Text(subtitle, style = Type.scaled(13), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    trouble?.let {
                        Column(Modifier.padding(top = 4.dp), Arrangement.spacedBy(6.dp)) {
                            Text(it.diagnosis.headline, style = Type.scaled(12), color = c.danger)
                            Text(stringResource(R.string.env_retrying, it.attempts), style = Type.scaled(12), color = c.muted)
                            TraceId(it.traceId)
                        }
                    }
                }
                Symbol(Sym.ExpandDown, 12, Modifier.rotate(if (expanded) 180f else 0f), tint = c.tertiary)
            }
            val texts = listOf(R.string.env_use_menu, R.string.env_pin, R.string.env_unpin, R.string.env_reconnect, R.string.env_remove).map { stringResource(it) }
            PagedMenu(menu, { menu = false }) {
                buildList {
                    if (!active) add(MenuItem(texts[0], Sym.CheckCircle, run = use))
                    add(MenuItem(texts[if (m.pinned) 2 else 1], if (m.pinned) Sym.Unpin else Sym.Pin) { viewModel.setPinned(m, !m.pinned) })
                    if (active) add(MenuItem(texts[3], Sym.Refresh, run = reconnect))
                    add(MenuItem(texts[4], Sym.Delete, destructive = true, run = onRemove))
                }
            }
        }
        if (expanded) Column(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 16.dp), Arrangement.spacedBy(12.dp)) {
            trouble?.let { DiagnosisDetails(it) }
            var typed by rememberSaveable(m.url) { mutableStateOf(m.url) }
            var failed by remember { mutableStateOf(false) }
            val scope = rememberCoroutineScope()
            if (m.hostId != null) Text(stringResource(R.string.env_managed), style = Type.scaled(13), color = c.muted)
            else FormField(typed, { typed = it }, stringResource(R.string.env_url), placeholder = stringResource(R.string.env_address_hint), keyboard = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
            Row(horizontalArrangement = Arrangement.spacedBy(18.dp), verticalAlignment = Alignment.CenterVertically) {
                val plain = FontWeight.Normal
                if (m.hostId == null) LinkButton(stringResource(R.string.env_save), { scope.launch { failed = !viewModel.saveAddress(m, typed) } }, color = c.fg, enabled = typed != m.url)
                if (active) {
                    val label = stringResource(R.string.env_reconnect_spoken)
                    LinkButton(stringResource(R.string.env_reconnect), reconnect, Modifier.semantics { contentDescription = label }, weight = plain, color = c.muted)
                } else {
                    val label = stringResource(R.string.env_use_spoken, m.label)
                    LinkButton(stringResource(R.string.env_use), use, Modifier.semantics { contentDescription = label }, weight = plain, color = c.muted)
                }
                LinkButton(stringResource(if (m.pinned) R.string.env_unpin else R.string.env_pin), { viewModel.setPinned(m, !m.pinned) }, weight = plain, color = c.muted)
                Spacer(Modifier.weight(1f))
                val label = stringResource(R.string.env_remove_action)
                LinkButton(stringResource(R.string.env_remove), onRemove, Modifier.semantics { contentDescription = label }, weight = plain, color = c.danger)
            }
            if (failed) InfoAlert(stringResource(R.string.env_not_saved_title), stringResource(R.string.env_not_saved_detail)) { failed = false }
        }
    }
}

/** A long press copies it: a tap opens the row. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TraceId(id: String) {
    val c = Fondation.colors
    val copy = rememberCopy()
    val label = stringResource(R.string.env_copy_trace, id)
    Row(Modifier.combinedClickable(onLongClickLabel = label, onLongClick = { copy(id) }, onClick = {}), Arrangement.spacedBy(4.dp)) {
        Text(stringResource(R.string.env_trace), style = Type.scaled(12), color = c.danger)
        Text(id, style = Type.scaled(12).copy(textDecoration = TextDecoration.Underline), color = c.danger)
    }
}

@Composable
private fun DiagnosisDetails(t: Trouble) {
    val c = Fondation.colors
    val copy = rememberCopy()
    val d = t.diagnosis
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) { d.hops.forEach { Text(it.text, style = Type.scaled(14), color = if (it.failed) c.danger else c.muted) } }
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(stringResource(R.string.env_what_to_try), style = Type.scaled(14, FontWeight.Bold), color = c.fg)
        d.steps.forEachIndexed { i, s -> Text("${i + 1}. $s", style = Type.scaled(14), color = c.muted) }
    }
    SelectionContainer { Text(d.facts, style = Type.scaled(12, design = FontDesign.Monospaced), color = c.muted) }
    CapsuleButton(stringResource(R.string.env_copy_diagnostics), { copy(d.copy) }, Modifier.fillMaxWidth(), symbol = Sym.Copy, size = 15, readable = true)
}

@Composable
private fun LinkedSection(list: List<LinkedRow>, from: String, onOpen: (uniffi.fondation_client_core.LinkedMachine) -> Unit) = Group(stringResource(R.string.env_linked_from, from)) {
    val c = Fondation.colors
    GroupedCard {
        list.forEachIndexed { i, (m, answers) ->
            if (i > 0) RowSeparator(inset = 16)
            val bad = m.expired || answers == false
            Column(Modifier.fillMaxWidth().combinedClickable { onOpen(m) }.semantics(mergeDescendants = true) {}.padding(16.dp), Arrangement.spacedBy(2.dp)) {
                Text(m.name, style = Type.scaled(16, FontWeight.Bold), color = c.fg)
                Text(
                    stringResource(if (m.expired) R.string.env_link_expired else if (answers == false) R.string.env_link_silent else R.string.env_link_reachable),
                    style = Type.scaled(12), color = if (bad) c.danger else c.muted, maxLines = 2,
                )
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
private fun Modifier.combinedClickable(onClick: () -> Unit): Modifier = this.then(Modifier.combinedClickable(onLongClick = null, onClick = onClick))
