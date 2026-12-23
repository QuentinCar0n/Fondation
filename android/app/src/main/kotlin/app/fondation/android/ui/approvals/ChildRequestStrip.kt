package app.fondation.android.ui.approvals

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.ThreadScope
import kotlin.math.min
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.ApprovalSubject
import uniffi.fondation_client_core.ChildRequest
import uniffi.fondation_client_core.ChildRequestKind
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.approvalSummary
import uniffi.fondation_client_core.approvalWords
import androidx.lifecycle.compose.collectAsStateWithLifecycle

/** Above the composer: what the sub-agents of this chat ask. */
@Composable
fun ThreadScope.ChildRequestStrip() {
    val requests = remember(threadId) { ChildRequests(threadId, graph.daemon) }
    val connection by graph.repository.connection.collectAsStateWithLifecycle()
    LaunchedEffect(requests, connection) { if (connection == ConnectionState.ONLINE) requests.follow() }
    ChildRequestList(requests, actions.canAct)
}

@Composable
fun ChildRequestList(requests: ChildRequests, canAct: Boolean) {
    if (requests.list.isEmpty()) return
    val most = min(320, LocalConfiguration.current.screenHeightDp / 2)
    Column(Modifier.testTag("fd.child.requests").fillMaxWidth().heightIn(max = most.dp).verticalScroll(rememberScrollState())) {
        requests.list.forEach { request ->
            key(request.id) {
                Column(Modifier.fillMaxWidth().background(Fondation.colors.screen.copy(alpha = 0.96f), RoundedCornerShape(20.dp)).padding(horizontal = 14.dp, vertical = 8.dp), Arrangement.spacedBy(8.dp)) {
                    Text(request.title, style = Type.dynamic(14, FontWeight.Bold), color = RequestColors.fg)
                    when (val kind = request.kind) {
                        is ChildRequestKind.Approval -> ChildApproval(request, kind, requests, canAct)
                        is ChildRequestKind.Question -> ChildQuestion(request, kind, requests, canAct)
                    }
                    AnswerFailure(requests.status(request).failure)
                }
            }
        }
    }
}

@Composable
private fun ChildApproval(request: ChildRequest, kind: ChildRequestKind.Approval, requests: ChildRequests, canAct: Boolean) {
    val scope = rememberCoroutineScope()
    val summary = remember(kind) { approvalSummary(kind.message, kind.command, null) }
    ApprovalCardView(
        ApprovalCardContent(
            ApprovalSubject.COMMAND, summary, "${approvalWords().header}: ${summary.headline}", command = kind.command?.takeIf { it.isNotBlank() }, allowsNote = false,
            enabled = canAct && request.requestId != null && !requests.status(request).sending,
        ),
        onAnswer = { verb, _ -> scope.launch { requests.approve(request, verb) } }, requestId = request.requestId,
    )
}

@Composable
private fun ChildQuestion(request: ChildRequest, kind: ChildRequestKind.Question, requests: ChildRequests, canAct: Boolean) {
    val c = Fondation.colors
    val scope = rememberCoroutineScope()
    val focus = LocalFocusManager.current
    var text by rememberSaveable { mutableStateOf("") }
    val enabled = canAct && request.requestId != null && !requests.status(request).sending
    val send = { said: String -> scope.launch { if (requests.answer(request, said)) withContext(Dispatchers.Main) { text = ""; focus.clearFocus() } }; Unit }
    Text(kind.prompt, style = Type.dynamic(15), color = RequestColors.fg)
    kind.options.forEach { option ->
        Box(
            Modifier.fillMaxWidth().heightIn(min = 44.dp).alpha(if (enabled) 1f else 0.5f).pressable({ send(option) }, enabled = enabled, pressedScale = 1f)
                .background(c.overlay.copy(alpha = if (c.dark) 0.08f else 0.05f), RoundedCornerShape(12.dp)).padding(horizontal = 12.dp, vertical = 8.dp),
            Alignment.Center,
        ) { Text(option, style = Type.dynamic(15, FontWeight.Medium), color = RequestColors.fg, textAlign = TextAlign.Center) }
    }
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.Bottom) {
        val style = Type.dynamic(15)
        val ready = enabled && text.isNotBlank()
        BasicTextField(
            text, { text = it }, Modifier.weight(1f).testTag("fd.child.answer").semantics { contentDescription = kind.placeholder }, enabled = enabled, textStyle = style.copy(color = RequestColors.fg), maxLines = 4,
            keyboardOptions = KeyboardOptions(KeyboardCapitalization.Sentences, imeAction = ImeAction.Send), keyboardActions = KeyboardActions(onSend = { send(text) }), cursorBrush = SolidColor(c.primary),
            decorationBox = { field ->
                Box(Modifier.fillMaxWidth().heightIn(min = 44.dp).background(RequestColors.grouped, RoundedCornerShape(22.dp)).border(1.dp, RequestColors.border, RoundedCornerShape(22.dp)).padding(horizontal = 14.dp, vertical = 10.dp), Alignment.CenterStart) {
                    if (text.isEmpty()) Text(kind.placeholder, style = style, color = RequestColors.tertiaryFg)
                    field()
                }
            },
        )
        Box(
            Modifier.testTag("fd.child.send").size(44.dp).alpha(if (ready) 1f else 0.5f).pressable({ send(text) }, enabled = ready).background(c.primary, CircleShape).semantics { contentDescription = kind.sendLabel }, Alignment.Center,
        ) { Symbol(Sym.Send, 16, tint = c.onPrimary) }
    }
}
