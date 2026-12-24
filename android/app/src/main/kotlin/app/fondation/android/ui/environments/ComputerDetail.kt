package app.fondation.android.ui.environments

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.SavedMachine
import app.fondation.android.data.UiError
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.ToggleRow
import app.fondation.android.ui.pairing.Section
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.ComputerKind
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.computerKind
import uniffi.fondation_client_core.computerKindLabel
import uniffi.fondation_client_core.connectionAllows

/** The rights of a paired device, in the order they are shown. */
private val SCOPES = listOf(
    "orchestration:read" to R.string.detail_view_threads, "orchestration:operate" to R.string.detail_run_agents, "settings:write" to R.string.detail_change_settings,
    "providers:manage" to R.string.detail_manage_providers, "environment:maintain" to R.string.detail_update_environment, "terminal:operate" to R.string.detail_use_terminals,
    "filesystem:write" to R.string.detail_edit_files, "source-control:write" to R.string.detail_push, "diagnostics:read" to R.string.detail_diagnostics,
)

/** The machine in use: how it is reached, what this phone may do there, its providers and its update. */
@Composable
fun ComputerDetail(graph: AppGraph, viewModel: ComputerDetailViewModel, navigator: Navigator) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val shell by graph.repository.shell.collectAsStateWithLifecycle()
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    val trouble by graph.repository.trouble.collectAsStateWithLifecycle()
    val env = shell?.environment
    val machine = book.current
    val label = env?.name?.ifBlank { null } ?: machine?.label ?: stringResource(R.string.detail_this_mac)
    val connected = connection == ConnectionState.ONLINE
    var editing by rememberSaveable { mutableStateOf(false) }
    var removing by remember { mutableStateOf<String?>(null) }
    var gone by rememberSaveable { mutableStateOf(emptyList<String>()) }
    var byHand by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(viewModel, connected) { if (connected) viewModel.load() }
    FondationPage(
        onBack = navigator::back, title = { PageTitle(label) },
        actions = { LinkButton(stringResource(if (editing) R.string.done else R.string.detail_edit), { editing = !editing }, Modifier.padding(end = 8.dp)) },
    ) { padding ->
        Box(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(padding), Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 36.dp), Arrangement.spacedBy(21.dp)) {
                Section(stringResource(R.string.detail_connection)) {
                    ListRow(label, symbol = if (connected) Sym.CheckCircle else Sym.Bolt, value = stringResource(if (connected) R.string.env_connected else R.string.detail_not_connected))
                }
                if (state.outdated) UpdateSection(state, viewModel, label, connected, env?.daemonVersion)
                state.notice?.let { Text(it, Modifier.padding(horizontal = 16.dp), style = Type.dynamic(13), color = Fondation.colors.muted) }
                Section(stringResource(R.string.env_picker_title)) {
                    val kind = env?.let { computerKind(it.hostname, it.os, it.alwaysOn) } ?: ComputerKind.DESKTOP
                    ListRow(computerKindLabel(kind), symbol = kind.symbol(), value = env?.let { stringResource(R.string.detail_version, it.daemonVersion) } ?: stringResource(R.string.detail_version_unknown))
                    if (machine != null) { RowSeparator(inset = 56); ToggleRow(stringResource(R.string.env_pin), machine.pinned, { on -> graph.launch { machines.setPinned(machine, on) } }, detail = stringResource(R.string.detail_pin_hint), symbol = Sym.Pin) }
                }
                Routes(machine, env?.routes.orEmpty().filter { it !in gone }, connected, !connected && (connection == ConnectionState.REVOKED || trouble.refuses()), editing, { removing = it }) { navigator.open(Route.AddComputer(label, machine?.url?.takeIf { machine.hostId == null })) }
                Section(stringResource(R.string.detail_permissions), stringResource(R.string.detail_permissions_footer)) {
                    SCOPES.forEachIndexed { i, (scope, text) ->
                        if (i > 0) RowSeparator(inset = 16)
                        val allowed = connected && state.rights?.let { connectionAllows(it, scope) } == true
                        ListRow(stringResource(text), value = stringResource(if (allowed) R.string.detail_allowed else R.string.detail_not_granted))
                    }
                }
                Section(stringResource(R.string.detail_providers)) {
                    val u = state.update
                    state.providers.forEach { p ->
                        val can = u?.updatableProviders?.contains(p.instanceId) == true
                        val value = listOfNotNull(if (p.available) p.version else stringResource(R.string.detail_not_installed), u?.providerStates?.get(p.instanceId)).joinToString(" · ")
                        ListRow(p.label, symbol = Sym.Bot, value = value, onClick = if (can) null else ({ byHand = p.label }))
                        RowSeparator(inset = 56)
                        if (can) {
                            ListRow(stringResource(R.string.detail_update_named, p.label), symbol = Sym.Improved, enabled = connected && u.busyProviders.none { it == p.instanceId }, onClick = { viewModel.updateProvider(p.instanceId) })
                            RowSeparator(inset = 56)
                        }
                    }
                    ListRow(stringResource(R.string.detail_refresh_providers), symbol = Sym.Refresh, enabled = connected && !state.refreshing, onClick = viewModel::refreshProviders)
                }
                if (!state.outdated && connected) UpdateSection(state, viewModel, label, true, env?.daemonVersion)
            }
        }
    }
    val cancel = stringResource(R.string.cancel)
    removing?.let { r ->
        FondationAlert(stringResource(R.string.detail_remove_route, r), stringResource(R.string.detail_remove_route_detail), { removing = null }, listOf(AlertButton(stringResource(R.string.env_remove), destructive = true) { gone = gone + r }), cancel)
    }
    byHand?.let { InfoAlert(stringResource(R.string.detail_update_named, it), stringResource(R.string.detail_update_by_hand)) { byHand = null } }
    state.said?.let { InfoAlert(stringResource(if (it == Said.ProvidersRefreshed) R.string.detail_refreshed else R.string.detail_action_failed), null, viewModel::heard) }
}

private fun UiError?.refuses() = this == UiError.Unauthorized || this == UiError.Revoked || (this as? UiError.Server)?.code.let { it == 401 || it == 403 }

private fun ComputerKind.symbol(): Sym = when (this) {
    ComputerKind.SERVER -> Sym.Server
    ComputerKind.CLOUD -> Sym.IconCloud
    ComputerKind.LINUX -> Sym.Terminal
    ComputerKind.LAPTOP -> Sym.Laptop
    ComputerKind.DESKTOP, ComputerKind.MINI_PC, ComputerKind.WORKSTATION -> Sym.Computer
}

/** The address of this phone, then the ones the machine announces. */
@Composable
private fun Routes(machine: SavedMachine?, found: List<String>, connected: Boolean, refused: Boolean, editing: Boolean, onRemove: (String) -> Unit, onPair: () -> Unit) {
    val c = Fondation.colors
    val relay = machine?.hostId != null
    val hint = stringResource(R.string.detail_refused_hint)
    Section(stringResource(R.string.detail_routes), if (relay) stringResource(R.string.detail_relay_footer) else null) {
        val all = listOfNotNull(machine?.let { it.via to false }) + found.map { it to true }
        all.forEachIndexed { i, (route, auto) ->
            val own = i == 0 && !auto
            val how = stringResource(if (auto) R.string.detail_found else if (relay) R.string.env_connect else R.string.detail_paired)
            val inUse = stringResource(R.string.detail_in_use)
            val no = stringResource(R.string.detail_refused)
            val spoken = listOfNotNull("$route · $how", inUse.takeIf { own && connected }, no.takeIf { own && refused }, stringResource(R.string.detail_route_of, i + 1, all.size), hint.takeIf { own && refused }).joinToString(", ")
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 11.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                Column(Modifier.weight(1f).clearAndSetSemantics { contentDescription = spoken }, Arrangement.spacedBy(2.dp)) {
                    Text(route, style = Type.scaled(14, design = FontDesign.Monospaced), color = c.fg, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(how, style = Type.dynamic(13), color = c.muted)
                        if (own && connected) Mark(inUse, c.primary)
                        if (own && refused) Mark(no, c.danger)
                    }
                    if (own && refused) Text(hint, style = Type.dynamic(13), color = c.muted)
                }
                if (editing && auto) SymbolButton(Sym.Remove, stringResource(R.string.detail_remove_route_spoken, route), { onRemove(route) }, box = 44, tint = c.danger)
            }
            RowSeparator(inset = 16)
        }
        ListRow(stringResource(R.string.detail_add_route), symbol = Sym.Add, onClick = onPair)
        RowSeparator(inset = 56)
        ListRow(stringResource(R.string.detail_pair_directly), symbol = Sym.Link, onClick = onPair)
    }
}

@Composable
private fun Mark(text: String, color: Color) =
    Text(text, Modifier.background(color.copy(alpha = 0.15f), CircleShape).padding(horizontal = 6.dp, vertical = 2.dp), style = Type.scaled(12, FontWeight.SemiBold), color = color)

/** "Fondation": the version of the machine, a newer one, and how its install goes. */
@Composable
private fun UpdateSection(state: DetailState, viewModel: ComputerDetailViewModel, host: String, connected: Boolean, shellVersion: String?) {
    val c = Fondation.colors
    val context = LocalContext.current
    var asking by remember { mutableStateOf<String?>(null) }
    val unknown = stringResource(R.string.detail_unknown)
    val version = state.update?.version ?: shellVersion ?: unknown
    val release = state.release?.takeIf { state.outdated || it.fromVersion == version }
    val target = release?.targetVersion
    val small = Type.dynamic(13)
    val stage = when (state.stage) { null -> null; "resuming" -> R.string.detail_resuming; "installing" -> R.string.detail_installing; else -> R.string.detail_downloading }
    Section(stringResource(R.string.product)) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 11.dp), Arrangement.spacedBy(4.dp)) {
            Text(if (state.outdated && release == null) stringResource(R.string.detail_update_required) else stringResource(R.string.detail_version, release?.fromVersion ?: version), style = Type.scaled(16), color = c.fg)
            state.organization?.let { Text(stringResource(R.string.detail_managed_by, it), style = small, color = c.muted) }
            when {
                stage != null -> Text(stringResource(stage), style = small, color = c.muted)
                state.outdated && release == null -> Text(stringResource(R.string.detail_needs_newer), style = small, color = c.muted)
                release != null -> Text(
                    if (target != null) stringResource(R.string.detail_available, target) else stringResource(if (state.outdated) R.string.detail_none_yet else R.string.detail_up_to_date), style = small, color = c.muted,
                )
            }
            if (target != null && state.update?.canUpdateItself != true) Text(stringResource(R.string.detail_update_there), style = small, color = c.muted)
            state.error?.let { SelectionContainer { Text(it, style = small, color = c.danger) } }
        }
        state.supportUrl?.let { url ->
            RowSeparator(inset = 16)
            ListRow(stringResource(R.string.detail_help_from, state.organization.orEmpty()), symbol = Sym.OpenOutside, onClick = { runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } })
        }
        RowSeparator(inset = 16)
        ListRow(stringResource(if (state.checking) R.string.host_checking else R.string.detail_check), symbol = Sym.Refresh, enabled = connected && !state.checking && state.stage == null, onClick = viewModel::checkNow)
        if (target != null && state.update?.canUpdateItself == true) {
            RowSeparator(inset = 56)
            ListRow(if (state.outdated && state.error != null) stringResource(R.string.detail_retry_update) else stringResource(R.string.detail_update_to, target), symbol = Sym.Improved, enabled = connected && state.stage == null, onClick = { asking = target })
        }
    }
    asking?.let { t ->
        FondationAlert(
            stringResource(R.string.detail_update_title, host),
            stringResource(if (state.update?.byTheApp == true) R.string.detail_update_app else if (state.outdated) R.string.detail_update_old else R.string.detail_update_server, t), { asking = null },
            listOf(AlertButton(stringResource(R.string.detail_update)) { viewModel.install(t) }), stringResource(R.string.cancel),
        )
    }
}
