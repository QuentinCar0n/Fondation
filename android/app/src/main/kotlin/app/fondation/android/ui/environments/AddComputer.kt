package app.fondation.android.ui.environments

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.AppGraph
import app.fondation.android.R
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.FormField
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.pairing.ApprovalCode
import app.fondation.android.ui.pairing.PairingState
import app.fondation.android.ui.pairing.PairingViewModel
import app.fondation.android.ui.pairing.ScanSheet
import app.fondation.android.ui.pairing.pairingFailure
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.parsePairingLink
import uniffi.fondation_client_core.typedAddress

/** "Add computer": its code, its address, or a machine of the account. [linked]: a machine to pair with, address known. */
@Composable
fun AddComputerSheet(graph: AppGraph, viewModel: PairingViewModel, navigator: Navigator, linked: String?, linkedAddress: String?, onClose: () -> Unit, onPaired: () -> Unit) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val account by graph.account.state.collectAsStateWithLifecycle()
    val book by graph.machines.state.collectAsStateWithLifecycle()
    val c = Fondation.colors
    var address by rememberSaveable { mutableStateOf(linkedAddress.orEmpty()) }
    var code by rememberSaveable { mutableStateOf("") }
    var scanning by remember { mutableStateOf(false) }
    var refused by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(state) { if (state == PairingState.Done) onPaired() }
    if (scanning) return ScanSheet({ scanning = false }) { scanned -> scanning = false; if (parsePairingLink(scanned) == null) refused = true else viewModel.onLink(scanned) }
    val badAddress = stringResource(R.string.env_bad_address)
    val codeNeeded = stringResource(R.string.env_code_needed)
    val silent = stringResource(R.string.pair_no_answer)
    val connecting = state is PairingState.Working || state is PairingState.WaitingApproval
    fun add() {
        val url = typedAddress(address)
        val known = book.saved.firstOrNull { it.url == url }
        error = null
        when {
            url == null -> error = badAddress
            // Already paired there: no code needed.
            code.isBlank() && known != null -> graph.launch { if (useMachine(known)) onClose() else error = codeNeeded }
            code.isBlank() -> error = codeNeeded
            else -> viewModel.onAddress(url, code)
        }
    }
    Column(Modifier.fillMaxSize().imePadding()) {
        SheetHeader(
            linked?.let { stringResource(R.string.env_connect_to, it) } ?: stringResource(R.string.title_add_computer),
            leading = { LinkButton(stringResource(R.string.cancel), onClose, weight = FontWeight.Normal) },
            trailing = {
                if (connecting) { val label = stringResource(R.string.env_connecting_spoken); Spinner(Modifier.padding(end = 12.dp).semantics { contentDescription = label }) }
                else { val label = stringResource(R.string.title_add_computer); LinkButton(stringResource(R.string.env_add), ::add, Modifier.semantics { contentDescription = label }, enabled = address.isNotBlank()) }
            },
        )
        Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().align(Alignment.CenterHorizontally).verticalScroll(rememberScrollState()).padding(20.dp), Arrangement.spacedBy(18.dp)) {
            (state as? PairingState.WaitingApproval)?.let { Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) { ApprovalCode(it.verificationCode) } }
            val scan = stringResource(R.string.env_scan_spoken)
            Column(
                Modifier.fillMaxWidth().pressable({ if (!connecting) scanning = true }).semantics(mergeDescendants = true) { contentDescription = scan }.background(c.groupedCard, Shapes.card).heightIn(min = 200.dp).padding(16.dp),
                Arrangement.spacedBy(10.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
            ) {
                Symbol(Sym.QrCode, 34, tint = c.fg)
                Text(stringResource(R.string.env_scan), style = Type.scaled(15, FontWeight.SemiBold), color = c.fg)
                Text(stringResource(R.string.env_scan_detail), style = Type.scaled(13), color = c.muted, textAlign = TextAlign.Center)
            }
            Text(stringResource(R.string.env_or_type), Modifier.fillMaxWidth(), style = Type.scaled(13, FontWeight.SemiBold), color = c.muted, textAlign = TextAlign.Center)
            FormField(address, { address = it; error = null }, stringResource(R.string.env_address), placeholder = stringResource(R.string.env_address_hint), keyboard = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
            FormField(code, { code = it; error = null }, stringResource(R.string.env_code), placeholder = stringResource(R.string.env_code_hint), keyboard = KeyboardOptions(autoCorrectEnabled = false))
            Text(linked?.let { stringResource(R.string.env_add_linked_note, it) } ?: stringResource(R.string.env_add_note), style = Type.scaled(13), color = c.muted)
            (error ?: (state as? PairingState.Failed)?.let { pairingFailure(it.error) ?: silent })?.let {
                Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Assertive }, style = Type.scaled(13), color = c.danger)
            }
            if (account.loaded && !account.signedIn) Column(Modifier.fillMaxWidth().padding(top = 6.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
                CapsuleButton(stringResource(R.string.env_connect_sign_in), { navigator.open(Route.Account) }, Modifier.fillMaxWidth(), readable = true)
                Text(stringResource(R.string.env_connect_promise), style = Type.scaled(13), color = c.muted, textAlign = TextAlign.Center)
            }
            Column(Modifier.padding(top = 6.dp), Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.env_or_relay), Modifier.padding(horizontal = 4.dp), style = Type.scaled(13, FontWeight.Medium), color = c.muted)
                ConnectSection(graph, navigator, onConnected = onPaired)
            }
        }
    }
    if (refused) InfoAlert(stringResource(R.string.pair_refused_title), stringResource(R.string.pair_refused_detail)) { refused = false }
}
