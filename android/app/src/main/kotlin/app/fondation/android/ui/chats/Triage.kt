package app.fondation.android.ui.chats

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.BuildConfig
import app.fondation.android.R
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.DaemonAnswer
import app.fondation.android.data.FondationRepository
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.rememberVerifiedCopy
import app.fondation.android.ui.shell.PendingInsert
import app.fondation.android.ui.shell.ShellModel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import uniffi.fondation_client_core.noProjectId

private const val COMMAND = "fondationd triage"
private const val SLOW_MS = 30_000L

/** "Triage an issue": the machine prepares a session, the user reads its prompt in a draft and sends it. */
class Triage(private val repo: FondationRepository, private val api: DaemonApi) {
    private val _failure = MutableStateFlow<String?>(null)
    val failure: StateFlow<String?> = _failure.asStateFlow()
    fun failureSeen() { _failure.value = null }

    suspend fun start(shell: ShellModel) {
        val scratch = api.postSlow("/api/shell/no-project", "{}", SLOW_MS).getOrNull()
        val project = scratch?.let { noProjectId(it.status.toUShort(), it.body) } ?: return fail(scratch, "This machine cannot start threads without a project.")
        val body = buildJsonObject { putJsonObject("client") { put("label", "Fondation Android"); put("version", BuildConfig.VERSION_NAME); put("platform", "android") } }.toString()
        val prepared = api.postSlow("/api/triage/prepare", body, SLOW_MS).getOrNull()
        val prompt = prepared?.takeIf { it.ok }?.let { a -> runCatching { Json.parseToJsonElement(a.body).jsonObject["prompt"]?.jsonPrimitive?.contentOrNull }.getOrNull() } ?: return fail(prepared, "The server could not prepare it.")
        repo.call { refreshShell() }
        shell.openDraft(project, PendingInsert(null, project, prompt, null))
    }

    private fun fail(answer: DaemonAnswer?, otherwise: String) { _failure.value = answer?.takeIf { !it.ok }?.body?.trim()?.ifEmpty { null } ?: otherwise }
}

/** Why the triage did not start, and the way to do it by hand. */
@Composable
fun TriageAlert(triage: Triage) {
    val failure by triage.failure.collectAsStateWithLifecycle()
    var notCopied by remember { mutableStateOf(false) }
    val copy = rememberVerifiedCopy { notCopied = true }
    failure?.let {
        FondationAlert(
            stringResource(R.string.triage_failed), stringResource(R.string.triage_failed_detail, it), triage::failureSeen,
            listOf(AlertButton(stringResource(R.string.triage_copy)) { copy(COMMAND) }), stringResource(R.string.ok),
        )
    }
    if (notCopied) InfoAlert(stringResource(R.string.triage_not_copied), stringResource(R.string.triage_not_copied_detail)) { notCopied = false }
}
