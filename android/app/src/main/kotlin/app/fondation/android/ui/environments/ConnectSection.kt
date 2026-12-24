package app.fondation.android.ui.environments

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.AccountState
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.HostLaunch
import app.fondation.android.data.MachineBookState
import app.fondation.android.data.SavedMachine
import app.fondation.android.data.UiError
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.chats.PagedMenu
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.RowSeparator
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import uniffi.fondation_client_core.AccountHost
import uniffi.fondation_client_core.HostLaunchStep

/** Saved computers whose machine left the account. Only once the list of the account is known. */
internal fun orphans(book: MachineBookState, account: AccountState): List<SavedMachine> {
    val o = account.overview?.takeIf { account.signedIn && it.hostsError == null } ?: return emptyList()
    return book.saved.filter { m -> m.hostId != null && o.hosts.none { it.id == m.hostId } }
}

/** The machines of the account. A tap connects to one. [onConnected] runs then (a sheet closes). */
@Composable
fun ConnectSection(graph: AppGraph, navigator: Navigator, onConnected: () -> Unit = {}) {
    val account by graph.account.state.collectAsStateWithLifecycle()
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val host by graph.host.state.collectAsStateWithLifecycle()
    val trouble by graph.repository.trouble.collectAsStateWithLifecycle()
    val open = { navigator.open(Route.Account) }
    val o = account.overview
    Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
        SmallHeading(stringResource(R.string.env_connect))
        GroupedCard {
            when {
                !account.signedIn -> ListRow(stringResource(R.string.env_connect_sign_in), symbol = Sym.Browser, chevron = true, onClick = open)
                o?.hostsError != null -> ListRow(
                    stringResource(R.string.env_connect_failed), detail = o.hostsError, symbol = Sym.Warning,
                    trailing = { LinkButton(stringResource(R.string.retry), { graph.account.launch { reload() } }) },
                )
                o == null -> ListRow(stringResource(R.string.env_connect_loading))
                o.hosts.isEmpty() -> ListRow(stringResource(R.string.env_connect_none))
            }
            val hosts = o?.hosts.orEmpty().takeIf { account.signedIn }.orEmpty()
            hosts.forEachIndexed { i, h ->
                if (i > 0) RowSeparator(inset = 56)
                val current = book.chosen == FondationRepository.CONNECT_PREFIX + h.id
                val connected = current && book.connected
                ListRow(
                    h.name, detail = hostStatus(h, current, connected, trouble), symbol = Sym.Browser, onClick = { graph.launch { useHost(h.id, h.name) }; onConnected() },
                    trailing = {
                        SymbolButton(Sym.Info, stringResource(R.string.env_manage, h.name), open, size = 17, box = 44)
                        if (connected) Symbol(Sym.Check, 15, tint = Fondation.colors.emerald)
                    },
                )
                LaunchRow(graph, h, connected, host.launch?.takeIf { it.hostId == h.id }, connected && host.appClosed)
            }
            orphans(book, account).forEachIndexed { i, m ->
                if (i > 0 || hosts.isNotEmpty() || o?.hosts?.isEmpty() == true) RowSeparator(inset = 56)
                OrphanRow(m, open) { graph.launch { removeMachine(m) } }
            }
        }
    }
}

@Composable
private fun hostStatus(h: AccountHost, current: Boolean, connected: Boolean, trouble: UiError?): String = when {
    connected -> stringResource(R.string.env_host_online)
    current && trouble is UiError.Trust -> stringResource(R.string.env_host_failed, trouble.detail, h.name)
    current && trouble is UiError.Other -> stringResource(R.string.env_host_failed, trouble.detail.trimEnd('.') + ".", h.name)
    current && h.online -> stringResource(R.string.env_host_checking)
    h.online -> stringResource(R.string.env_host_available)
    else -> stringResource(R.string.env_host_offline, h.name)
}

/** "Start Fondation on ..." when the machine is away, "Open ..." when only its app is closed, then how it goes. */
@Composable
private fun LaunchRow(graph: AppGraph, h: AccountHost, connected: Boolean, launch: HostLaunch?, appClosed: Boolean) {
    val start = { graph.host.launch(h.id, h.name) }
    if (launch == null && (connected || h.online) && !appClosed) return
    RowSeparator(inset = 56)
    if (launch == null) return if (appClosed) ListRow(stringResource(R.string.env_open, h.name), detail = stringResource(R.string.env_open_hint), symbol = Sym.Window, chevron = true, onClick = start)
    else ListRow(stringResource(R.string.env_start, h.name), detail = stringResource(R.string.env_start_hint), symbol = Sym.Power, chevron = true, onClick = start)
    val seconds = stringResource(R.string.env_seconds, launch.seconds)
    val (label, detail) = when (val s = launch.step) {
        HostLaunchStep.Reaching -> stringResource(R.string.env_reaching, h.name) to seconds
        HostLaunchStep.Opening -> stringResource(R.string.env_opening) to null
        HostLaunchStep.WaitingForApp -> stringResource(R.string.env_waiting_app) to seconds
        HostLaunchStep.Done -> stringResource(R.string.env_is_open, h.name) to null
        HostLaunchStep.Unreachable -> stringResource(R.string.env_no_answer, h.name) to stringResource(R.string.env_no_answer_detail)
        is HostLaunchStep.Failed -> stringResource(R.string.env_start_failed) to s.message
    }
    ListRow(
        label, detail = detail, symbol = if (launch.running) Sym.Timer else if (launch.step == HostLaunchStep.Done) Sym.CheckCircle else Sym.Warning,
        trailing = { if (launch.running) Spinner(size = 16) else LinkButton(stringResource(R.string.ok), graph.host::launchSeen, size = 16) },
    )
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun OrphanRow(m: SavedMachine, onOpen: () -> Unit, onRemove: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val remove = stringResource(R.string.env_remove_from_device)
    Box(Modifier.combinedClickable(onLongClickLabel = remove, onLongClick = { menu = true }, onClick = onOpen)) {
        ListRow(m.label, detail = stringResource(R.string.env_removed_from_account), symbol = Sym.Browser, value = stringResource(R.string.env_open_account))
        PagedMenu(menu, { menu = false }) { listOf(MenuItem(remove, Sym.Delete, destructive = true, run = onRemove)) }
    }
}
