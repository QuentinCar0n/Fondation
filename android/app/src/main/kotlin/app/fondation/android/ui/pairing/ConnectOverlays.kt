package app.fondation.android.ui.pairing

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.data.AccountRepository
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.environments.ConnectSection
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.pairingTexts

private const val OPT_OUT = "fondation.mobile.connectOnboarding.optOut."

/** Reads the account while the app is in front, in every state of the app, and hurries a connection lost in the background. */
@Composable
fun FollowAccount(graph: AppGraph) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(graph, lifecycle) {
        var first = true
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            if (!first && graph.repository.chosen.value != null && graph.repository.connection.value == ConnectionState.OFFLINE) graph.launch { repository.retryNow() }
            first = false
            val job = graph.account.follow()
            try { awaitCancellation() } finally { job.cancel() }
        }
    }
}

/** "Sign in", from the header of the list. It closes once somebody is signed in. */
@Composable
fun SignInSheet(account: AccountRepository, navigator: Navigator) {
    val state by account.state.collectAsStateWithLifecycle()
    LaunchedEffect(state.signedIn) { if (state.signedIn) navigator.back() }
    LaunchedEffect(Unit) { account.reload() }
    Column(Modifier.fillMaxSize().imePadding()) {
        SheetHeader(
            stringResource(R.string.title_sign_in), leading = { LinkButton(stringResource(R.string.cancel), navigator::back, weight = FontWeight.Normal) },
            trailing = { LinkButton(stringResource(R.string.settings), { navigator.back(); navigator.shell.openSettings() }) },
        )
        Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().align(Alignment.CenterHorizontally).verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(20.dp)) { SignInPage(state, account) }
    }
}

/** What the account and the machine have to say over any screen. */
@Composable
fun ScreenScope.ConnectOverlay() {
    val account by graph.account.state.collectAsStateWithLifecycle()
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    var later by remember { mutableStateOf(false) }
    LaunchedEffect(connection) { if (connection != ConnectionState.REVOKED) later = false }
    // Approved while the app runs: the machines to choose from, once.
    var before by remember { mutableStateOf<Boolean?>(null) }
    LaunchedEffect(account.loaded, account.approved, account.signedIn) {
        val id = account.overview?.profile?.id
        if (before == false && account.approved && id != null && !graph.settings.await().bool(OPT_OUT + id)) navigator.open(Route.SetUpConnect)
        if (account.loaded) before = account.approved
    }
    val failure = account.failure
    val devices = account.newDevices
    when {
        failure != null -> InfoAlert(failure.title, failure.message, graph.account::failureSeen)
        connection == ConnectionState.REVOKED && !later -> FondationAlert(
            stringResource(R.string.pair_again_title), pairingTexts().deviceRemoved, { later = true },
            listOf(AlertButton(stringResource(R.string.pair_again)) { navigator.open(Route.ScanCode) }), stringResource(R.string.pair_not_now),
        )
        devices != null -> InfoAlert(devices.title, devices.message, graph.account::newDevicesSeen)
    }
}

/** "Set up Fondation Connect": the machines of the account, right after this phone was approved. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SetUpConnectSheet(graph: AppGraph, navigator: Navigator) {
    val account by graph.account.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    var refreshing by remember { mutableStateOf(false) }
    fun refresh() { if (!refreshing) scope.launch { refreshing = true; graph.account.reload(); refreshing = false } }
    Column(Modifier.fillMaxSize().background(Fondation.colors.screen)) {
        SheetHeader(
            stringResource(R.string.title_set_up_fondation_connect),
            leading = { SymbolButton(Sym.Close, stringResource(R.string.close), navigator::back, box = 44) },
            trailing = { SymbolButton(Sym.Refresh, stringResource(R.string.account_refresh_environments), ::refresh, box = 44) },
        )
        PullToRefreshBox(refreshing, ::refresh, Modifier.fillMaxSize()) {
            Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().align(Alignment.TopCenter).verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 16.dp), Arrangement.spacedBy(16.dp)) {
                ConnectSection(graph, navigator)
                account.overview?.profile?.id?.let { id ->
                    LinkButton(stringResource(R.string.account_dismiss_onboarding), { graph.launch { settings.await().set(OPT_OUT + id, true) }; navigator.back() }, Modifier.fillMaxWidth(), weight = FontWeight.Medium, color = Fondation.colors.muted)
                }
            }
        }
    }
}
