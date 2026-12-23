package app.fondation.android.ui.approvals

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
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
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.TimelineActions
import app.fondation.android.ui.thread.UiText
import app.fondation.android.ui.thread.text
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.LinkMachine
import uniffi.fondation_client_core.LinkSheetInput
import uniffi.fondation_client_core.RequestAction
import uniffi.fondation_client_core.TimelineEntry
import uniffi.fondation_client_core.TimelineLinkRequest
import uniffi.fondation_client_core.linkAccessLevels
import uniffi.fondation_client_core.linkSheet

private const val ANOTHER = "__another__"

/** The agent asks to link another machine to this environment. */
@Composable
fun LinkRequestCard(entry: TimelineEntry, request: TimelineLinkRequest, actions: TimelineActions) {
    val approved = request.approved
    if (approved != null) { AnsweredLine(if (approved) Sym.Check else Sym.Remove, request.title); return }
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<String?>(null) }
    val id = request.requestId
    val enabled = !busy && id != null && actions.canAct
    RequestCard(Modifier.testTag("fd.link.card").padding(bottom = 12.dp), spacing = 12, fill = Fondation.colors.groupedCard) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(request.title, Modifier.semantics { heading() }, style = Type.dynamic(17, FontWeight.Bold), color = RequestColors.fg)
            request.hint?.takeIf { it.isNotBlank() }?.let { RequestNote(it, 15) }
        }
        RequestButton(request.button, { id?.let { actions.open(Route.LinkRequest(actions.threadId, it)) } }, tone = RequestTone.Primary, enabled = enabled)
        Box(Modifier.fillMaxWidth(), Alignment.CenterEnd) {
            LinkButton(stringResource(R.string.decline), {
                busy = true
                failure = null
                scope.launch { failure = id?.let { actions.answerRequest(RequestAction.Link(it, false)) }; busy = false }
            }, size = 12, weight = FontWeight.Normal, color = RequestColors.secondaryFg, enabled = enabled)
        }
        AnswerFailure(failure)
        if (!actions.canOperate) RequestNote(stringResource(R.string.link_only_manager), 12)
    }
}

/** What the sheet of a link asks of the machine. */
class LinkSheetActions(val machines: suspend () -> List<LinkMachine>, val link: suspend (code: String, address: String?, access: String, onCode: (String) -> Unit) -> UiText?, val approve: suspend () -> String?)

/** Which machine, with which code, and what agents here may do there. */
@Composable
fun LinkRequestSheet(url: String?, known: List<LinkMachine>, does: LinkSheetActions, onClose: () -> Unit) {
    val scope = rememberCoroutineScope()
    var peers by remember { mutableStateOf(emptyList<LinkMachine>()) }
    var input by remember { mutableStateOf(LinkSheetInput(url, null, url.orEmpty(), "", "", null)) }
    val levels = remember { linkAccessLevels(false) }
    var access by rememberSaveable { mutableStateOf(levels.firstOrNull { it.isDefault }?.id ?: levels.first().id) }
    var busy by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<UiText?>(null) }
    var code by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(Unit) { peers = does.machines() }
    val sheet = remember(peers, known, input) { linkSheet(peers, known, input) }
    val name = sheet.targetName

    fun send() {
        if (busy || !sheet.ready) return
        busy = true
        failure = null
        scope.launch {
            failure = (if (sheet.usesExisting) null else does.link(sheet.code, input.address.takeIf { sheet.needsAddress }, access) { code = it }) ?: does.approve()?.let { UiText.Raw(it) }
            busy = false
            code = null
            if (failure == null) onClose()
        }
    }

    Column(Modifier.fillMaxWidth().imePadding()) {
        SheetHeader(sheet.title)
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp).navigationBarsPadding(), Arrangement.spacedBy(20.dp)) {
            RequestNote(stringResource(R.string.link_explanation), 14)
            if (url != null) Text(url, style = Type.dynamic(12, design = FontDesign.Monospaced), color = RequestColors.secondaryFg, maxLines = 1)
            if (sheet.picksMachine) {
                val linked = stringResource(R.string.linked)
                val apart = stringResource(R.string.not_connected)
                val rows = sheet.machines.map { RequestChoice(it.id, it.label, if (it.linked) linked else apart, symbol = Sym.Computer) } +
                    RequestChoice(ANOTHER, stringResource(R.string.another_address), stringResource(R.string.another_address_detail))
                RequestChoices(stringResource(R.string.machine_caps), rows, sheet.selected, enabled = !busy) { input = input.copy(choice = it) }
            }
            if (sheet.picksMachine && sheet.needsAddress) RequestField(
                input.address, { input = input.copy(address = it) }, "https://machine.tailnet.ts.net", stringResource(R.string.address), Modifier.testTag("fd.link.address"), !busy, KeyboardType.Uri,
            )
            sheet.addressWarning?.let { host -> Warning(stringResource(R.string.check_this_address), stringResource(R.string.check_this_address_detail), host) }
            if (sheet.usesExisting) RequestNote(stringResource(R.string.already_linked, name.orEmpty()), 14)
            else if (sheet.waiting) NotConnected(name.orEmpty()) { input = input.copy(manualFor = sheet.targetKey) }
            else if (sheet.selected != null) Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                RequestField(sheet.code, { input = input.copy(code = it, codeFor = sheet.targetKey) }, stringResource(R.string.paste_the_code), stringResource(R.string.pairing_code), Modifier.testTag("fd.link.code"), !busy, onDone = ::send)
                RequestNote(stringResource(R.string.create_a_link_on, name ?: stringResource(R.string.a_machine)), 12)
            }
            if (!sheet.usesExisting) {
                RequestChoices(stringResource(R.string.what_agents_may_do), levels.map { RequestChoice(it.id, it.label, it.detail) }, access, enabled = !busy) { access = it }
                RequestNote(stringResource(R.string.access_footer), 12)
            }
            code?.let { RequestNote(stringResource(R.string.link_waits_for_approval, it), 14) }
            AnswerFailure(failure?.text())
            RequestButton(sheet.button, ::send, Modifier.testTag("fd.link.send"), RequestTone.Primary, enabled = sheet.ready && !busy, busy = busy)
            RequestButton(stringResource(R.string.cancel), onClose, outlined = true)
        }
    }
}

@Composable
private fun Warning(title: String, detail: String, host: String) =
    Column(Modifier.fillMaxWidth().background(RequestColors.warningFg.copy(alpha = 0.12f), RoundedCornerShape(12.dp)).padding(12.dp), Arrangement.spacedBy(4.dp)) {
        Text(title, style = Type.dynamic(14, FontWeight.Bold), color = RequestColors.warningFg)
        RequestNote(detail, 13, RequestColors.fg)
        Text(host, style = Type.dynamic(13, design = FontDesign.Monospaced), color = RequestColors.fg)
    }

/** A machine of the app that is not linked: only a code made there links it. */
@Composable
private fun NotConnected(name: String, onManual: () -> Unit) = Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
    Column(Modifier.fillMaxWidth().background(RequestColors.warningFg.copy(alpha = 0.12f), RoundedCornerShape(12.dp)).padding(12.dp), Arrangement.spacedBy(4.dp)) {
        Text(stringResource(R.string.could_not_connect_to, name), style = Type.dynamic(14, FontWeight.Bold), color = RequestColors.fg)
        RequestNote(stringResource(R.string.reconnect_or_paste, name))
    }
    LinkButton(stringResource(R.string.use_pairing_code), onManual, size = 14, color = RequestColors.primaryText)
}
