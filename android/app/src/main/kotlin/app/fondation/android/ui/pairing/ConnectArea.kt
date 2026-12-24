package app.fondation.android.ui.pairing

import android.Manifest
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.BuildConfig
import app.fondation.android.R
import app.fondation.android.ui.areaViewModel
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.environments.ComputersRoute
import app.fondation.android.ui.registry.Area
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.registry.SettingsGroup
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.registry.ThreadSlot
import app.fondation.android.ui.shell.Gate
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.shell.pairingMessage
import app.fondation.android.ui.symbols.Sym
import uniffi.fondation_client_core.MachineLink

/** Account, sign-in and pairing with a machine (CONN). The account page is the sign-in, the wait and the profile. */
val ConnectArea = Area("connect") {
    screen<Route.Pairing> { PairingRoute(it.link) }
    screen<Route.Account> { AccountRoute() }
    screen<Route.SignIn> { SignInSheet(graph.account, navigator) }
    screen<Route.DeviceApproval> { AccountRoute() }
    screen<Route.Profile> { AccountRoute() }
    screen<Route.ProfilePhoto> { AccountRoute() }
    screen<Route.LinkMachine> { LinkMachineSheet(graph.account, navigator::back) }
    screen<Route.SetUpConnect> { SetUpConnectSheet(graph, navigator) }
    screen<Route.PairingIntro> {
        PairingIntro(pairing(), navigator::back, { navigator.open(Route.AddComputer()) }, ::pairedHere)
    }
    screen<Route.ScanCode> { ScanRoute() }
    settingsPage(
        SettingsPageSpec("Fondation Account", R.string.title_fondation_account, Sym.Account, SettingsGroup.Account, 10, row = R.string.title_manage_account) { AccountRoute(root = true) },
    )
    settingsPage(SettingsPageSpec("Environments", R.string.title_computers, Sym.Computer, SettingsGroup.Account, 40) { ComputersRoute(root = true) })
    overlay("connect", order = 50) { ConnectOverlay() }
    // Above the composer, as on the iPhone: under the header it would stand on the messages.
    threadSlot(ThreadSlot.AboveComposer, "connection", order = 1200) {
        val shell by graph.repository.shell.collectAsStateWithLifecycle()
        ConnectionChip(graph, navigator, working = shell?.activeThreads?.firstOrNull { it.id == threadId }?.status == "running")
    }
}

@Composable
fun ScreenScope.pairing(): PairingViewModel = areaViewModel { PairingViewModel(it.repository, BuildConfig.ACCOUNT_URL) }

/** A machine was paired: the shell starts on its chats. */
fun ScreenScope.pairedHere() {
    graph.gate.paired()
    navigator.shell.paired()
}

/** Pairing, before the app or over it. Once done, the shell starts on Chats with this machine. */
@Composable
fun ScreenScope.PairingRoute(link: String?) {
    val vm = pairing()
    val gate by graph.gate.state.collectAsStateWithLifecycle()
    val notifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { }
    PairingScreen(
        vm, notice = pairingMessage((gate as? Gate.Pairing)?.reason), link = link,
        onDone = {
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
            pairedHere()
        },
    )
}

/** The scanner alone, for a machine that removed this phone. */
@Composable
private fun ScreenScope.ScanRoute() {
    val vm = pairing()
    val state by vm.state.collectAsStateWithLifecycle()
    LaunchedEffect(state) { if (state == PairingState.Done) pairedHere() }
    val s = state
    when {
        s is PairingState.Working || s is PairingState.WaitingApproval || s == PairingState.Done -> PairingIntro(vm, navigator::back, {}, ::pairedHere)
        else -> {
            ScanSheet(navigator::back) { code -> vm.onCode(code) }
            if (s is PairingState.Failed) InfoAlert(stringResource(R.string.pair_failed), pairingFailure(s.error) ?: stringResource(R.string.pair_no_answer), vm::reset)
        }
    }
}

@Composable
private fun ScreenScope.AccountRoute(root: Boolean = false) {
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val links = book.current?.hostId?.let { mapOf(it to if (book.connected) MachineLink.ONLINE else MachineLink.CONNECTING) }.orEmpty()
    AccountScreen(graph.account, navigator, links, onBack = if (root && LocalTablet.current) null else navigator::back) { h -> graph.launch { useHost(h.id, h.name) } }
}
