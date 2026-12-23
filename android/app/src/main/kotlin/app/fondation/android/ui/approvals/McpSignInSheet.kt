package app.fondation.android.ui.approvals

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.UiText
import app.fondation.android.ui.thread.text
import kotlinx.coroutines.launch

/** Sign in to a tool server: the page in the browser, then the address it ended on, pasted here. */
@Composable
fun McpSignInSheet(server: String, mcp: McpSignIns, onClose: () -> Unit) {
    val scope = rememberCoroutineScope()
    val settings = LocalSettings.current
    val haptics = rememberHaptics()
    val context = LocalContext.current
    var page by remember { mutableStateOf<String?>(null) }
    // Holds a code: kept in memory only, not across a restart.
    var address by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<UiText?>(null) }
    LaunchedEffect(server) { if (mcp.state(server) == null) mcp.check(server) }

    fun work(block: suspend () -> Unit) {
        if (busy) return
        busy = true
        failure = null
        scope.launch { block(); busy = false }
    }
    fun openPage() = work {
        if (page == null) when (val s = mcp.start(server)) {
            is McpSignIns.Start.Page -> page = s.url
            is McpSignIns.Start.Failed -> { failure = s.why; return@work }
        }
        val opened = runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(page)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }.isSuccess
        if (!opened) failure = UiText.of(R.string.mcp_page_not_opened)
    }
    fun finish() {
        val typed = address.trim()
        if (typed.isEmpty()) return
        work {
            failure = mcp.finish(server, typed)
            if (failure == null) {
                address = ""
                haptics.play(HapticLevel.Success)
                settings.set(MCP_DONE, withName(settings.text(MCP_DONE), server))
                onClose()
            }
        }
    }

    Column(Modifier.fillMaxWidth().imePadding()) {
        SheetHeader(stringResource(R.string.mcp_sign_in_to, server))
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp).navigationBarsPadding(), Arrangement.spacedBy(20.dp)) {
            RequestNote(stringResource(R.string.mcp_explanation), 14)
            RequestButton(stringResource(R.string.mcp_open_page), ::openPage, Modifier.testTag("fd.mcp.open"), enabled = !busy, symbol = Sym.Browser, outlined = true)
            if (page != null) AddressField(address, { address = it }, !busy, ::finish)
            AnswerFailure(failure?.text())
            if (page != null) RequestButton(
                stringResource(if (busy) R.string.mcp_finishing else R.string.mcp_finish), ::finish, Modifier.testTag("fd.mcp.finish"), RequestTone.Primary, enabled = !busy && address.isNotBlank(),
            )
            if (mcp.state(server)?.ownedByFondation == true) RequestButton(
                stringResource(R.string.mcp_turn_off), { work { failure = mcp.turnOff(server); if (failure == null) onClose() } }, enabled = !busy, description = stringResource(R.string.mcp_turn_off_spoken, server), outlined = true,
            ) else RequestButton(stringResource(R.string.dont_ask_again), { settings.set(MCP_MUTED, withName(settings.text(MCP_MUTED), server)); onClose() }, enabled = !busy, outlined = true)
            RequestButton(stringResource(R.string.cancel), onClose, outlined = true)
        }
    }
}

@Composable
private fun AddressField(value: String, onValue: (String) -> Unit, enabled: Boolean, onDone: () -> Unit) {
    val label = stringResource(R.string.mcp_address_label)
    RequestField(value, onValue, "http://127.0.0.1:…/callback?code=…", label, Modifier.testTag("fd.mcp.address"), enabled, KeyboardType.Uri, onDone)
}

/** One line to paste something in, on the sheets of the requests. */
@Composable
internal fun RequestField(
    value: String, onValue: (String) -> Unit, placeholder: String, label: String, modifier: Modifier = Modifier, enabled: Boolean = true, keyboard: KeyboardType = KeyboardType.Text, onDone: () -> Unit = {},
) {
    val shape = RoundedCornerShape(12.dp)
    val style = Type.dynamic(16)
    BasicTextField(
        value, onValue, modifier.fillMaxWidth().semantics { contentDescription = label }, enabled = enabled, singleLine = true, textStyle = style.copy(color = RequestColors.fg), cursorBrush = SolidColor(RequestColors.primary),
        keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, false, keyboard, ImeAction.Done), keyboardActions = KeyboardActions(onDone = { onDone() }),
        decorationBox = { field ->
            Box(Modifier.fillMaxWidth().heightIn(min = 44.dp).background(RequestColors.card, shape).border(1.dp, RequestColors.border, shape).padding(horizontal = 14.dp, vertical = 10.dp), Alignment.CenterStart) {
                if (value.isEmpty()) Text(placeholder, style = style, color = RequestColors.tertiaryFg, maxLines = 1)
                field()
            }
        },
    )
}
