package app.fondation.android.ui.pairing

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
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
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.AccountRepository
import app.fondation.android.ui.components.GroupedCard
import app.fondation.android.ui.components.InlineNotice
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.PlainTextField
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.AccountHost
import uniffi.fondation_client_core.accountHostSpacesLeft
import uniffi.fondation_client_core.linkCodeText

/** "Link a machine": its code, then the machine that shows it. */
@Composable
fun LinkMachineSheet(account: AccountRepository, onClose: () -> Unit) {
    val state by account.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val c = Fondation.colors
    var code by rememberSaveable { mutableStateOf("") }
    var found by remember { mutableStateOf<AccountHost?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    val ready = code.count { !it.isWhitespace() } >= 8 && !busy
    fun find() {
        if (!ready) return
        scope.launch { busy = true; error = null; account.findLink(code).onSuccess { found = it }.onFailure { error = it.message }; busy = false }
    }
    Column(Modifier.fillMaxSize().imePadding()) {
        SheetHeader(stringResource(R.string.title_link_a_machine), leading = { LinkButton(stringResource(R.string.cancel), onClose, weight = FontWeight.Normal) })
        Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().align(Alignment.CenterHorizontally).verticalScroll(rememberScrollState()).padding(16.dp), Arrangement.spacedBy(16.dp)) {
            InlineNotice(stringResource(R.string.account_link_note))
            val h = found
            if (h == null) {
                GroupedCard {
                    val label = stringResource(R.string.account_link_code)
                    Box(Modifier.fillMaxWidth().padding(vertical = 14.dp), Alignment.Center) {
                        PlainTextField(
                            code, { code = linkCodeText(it) ?: it.uppercase().take(12) }, stringResource(R.string.account_link_hint), Modifier.fillMaxWidth().focusRequester(focus),
                            style = Type.scaled(22, FontWeight.Medium, FontDesign.Monospaced).copy(textAlign = TextAlign.Center),
                            action = ImeAction.Search, onAction = ::find, label = label,
                        )
                    }
                }
                GroupedCard { TextRow(stringResource(R.string.account_find_machine), ready) { find() } }
            } else {
                GroupedCard {
                    ListRow(
                        h.name, detail = listOfNotNull("${h.os} ${h.arch}".trim(), "Fondation ${h.version}", h.requestedIp).joinToString(" · "), symbol = Sym.Computer,
                        trailing = { Text(h.code, style = Type.scaled(15, design = FontDesign.Monospaced), color = c.fg) },
                    )
                }
                val space = state.overview?.let(::accountHostSpacesLeft) != 0u
                GroupedCard {
                    TextRow(stringResource(R.string.account_link_named, h.name), !busy && space) {
                        scope.launch { busy = true; error = null; account.link(h).onSuccess { onClose() }.onFailure { error = it.message }; busy = false }
                    }
                }
            }
            error?.let { Text(it, Modifier.padding(horizontal = 16.dp).semantics { liveRegion = LiveRegionMode.Assertive }, style = Type.dynamic(13), color = c.danger) }
        }
    }
}
