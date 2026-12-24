package app.fondation.android.ui.environments

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import app.fondation.android.data.uiError
import app.fondation.android.ui.projects.ProjectCalls
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import uniffi.fondation_client_core.CallPlan
import uniffi.fondation_client_core.ConnectionRights
import uniffi.fondation_client_core.MachineRelease
import uniffi.fondation_client_core.MachineUpdate
import uniffi.fondation_client_core.ProviderInfo
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.UpdateCheck
import uniffi.fondation_client_core.machineUpdate
import uniffi.fondation_client_core.machineUpdateCheck
import uniffi.fondation_client_core.machineUpdateRefusal
import uniffi.fondation_client_core.providerList

data class DetailState(
    val rights: ConnectionRights? = null,
    val providers: List<ProviderInfo> = emptyList(),
    val update: MachineUpdate? = null,
    val release: MachineRelease? = null,
    /** The machine is older than what the channel asks for: seen without the user asking. */
    val belowMinimum: Boolean = false,
    val checking: Boolean = false,
    /** An update runs: `downloading`, `installing`, `resuming`. */
    val stage: String? = null,
    val error: String? = null,
    val notice: String? = null,
    val organization: String? = null,
    val supportUrl: String? = null,
    val refreshing: Boolean = false,
    /** A short answer to a tap. */
    val said: Said? = null,
) {
    val outdated: Boolean get() = belowMinimum || release?.required == true
}

enum class Said { ProvidersRefreshed, ActionFailed }

/** The page of the machine in use: what this phone may do there, its providers, its own update. */
class ComputerDetailViewModel(private val repo: FondationRepository, private val api: DaemonApi) : ViewModel() {
    private val _state = MutableStateFlow(DetailState())
    val state: StateFlow<DetailState> = _state.asStateFlow()

    fun load() = viewModelScope.launch {
        val rights = ProjectCalls(api).rights()
        _state.update { it.copy(rights = rights) }
        readProviders()
        readPolicy()
        val u = readUpdate() ?: return@launch
        if (u.stage != null) return@launch follow(u.release?.targetVersion)
        if (u.canCheck && _state.value.release == null) (check(20_000) as? UpdateCheck.Checked)?.let { c -> _state.update { it.copy(belowMinimum = c.release.required) } }
    }

    private suspend fun readProviders() {
        api.get("/api/providers").getOrNull()?.takeIf { it.ok }?.let { a -> providerList(a.body)?.let { l -> _state.update { it.copy(providers = l) } } }
    }

    private suspend fun readPolicy() {
        val o = api.get("/api/managed-policy").getOrNull()?.takeIf { it.status == 200 }?.let { a -> runCatching { Json.parseToJsonElement(a.body).jsonObject }.getOrNull() } ?: return
        // Only links a browser or a mail app opens.
        val support = o["supportUrl"]?.jsonPrimitive?.contentOrNull?.takeIf { u -> listOf("https://", "http://", "mailto:").any { u.startsWith(it) } }
        _state.update { it.copy(organization = o["organization"]?.jsonPrimitive?.contentOrNull, supportUrl = support) }
    }

    private suspend fun readUpdate(timeoutMs: Long = 8_000): MachineUpdate? {
        val a = api.run(CallPlan(RequestMethod.GET, "/api/server/update", emptyList(), null, timeoutMs.toULong())).getOrNull()?.takeIf { it.status == 200 } ?: return null
        val u = runCatching { machineUpdate(a.body) }.getOrNull() ?: return null
        _state.update { it.copy(update = u, release = it.release ?: u.release, error = u.failure ?: it.error) }
        return u
    }

    private suspend fun check(timeoutMs: Long): UpdateCheck {
        val a = api.run(CallPlan(RequestMethod.POST, "/api/server/update/check", emptyList(), "{}", timeoutMs.toULong()))
        return a.fold({ machineUpdateCheck(it.status.toUShort(), it.body, false) }) { machineUpdateCheck(0u, "", it.uiError == UiError.Network && repo.trouble.value == null) }
    }

    fun checkNow() {
        if (_state.value.checking || _state.value.stage != null) return
        _state.update { it.copy(checking = true, error = null, notice = null) }
        viewModelScope.launch {
            val c = check(25_000)
            _state.update { s -> when (c) { is UpdateCheck.Checked -> s.copy(checking = false, release = c.release); is UpdateCheck.Refused -> s.copy(checking = false, error = c.text) } }
        }
    }

    fun install(target: String) {
        if (_state.value.stage != null) return
        _state.update { it.copy(stage = "downloading", error = null, notice = null) }
        viewModelScope.launch {
            val a = api.post("/api/server/update", buildJsonObject { put("targetVersion", target) }.toString()).getOrNull()
            val refused = machineUpdateRefusal((a?.status ?: 0).toUShort(), a?.body.orEmpty())
            if (refused != null) _state.update { it.copy(stage = null, error = refused) } else follow(target)
        }
    }

    /** Until the machine is back in the new version, or says why not. */
    private suspend fun follow(target: String?) {
        _state.update { it.copy(stage = it.stage ?: "downloading") }
        val before = _state.value.update?.version
        val end = System.nanoTime() + LIMIT_NS
        while (System.nanoTime() < end) {
            delay(700)
            val u = readUpdate(3_000)
            if (u == null) {
                // It restarts: no answer for a moment.
                _state.update { if (it.stage == "installing") it.copy(stage = "resuming") else it }
                continue
            }
            if (u.version == target || (target == null && u.version != before)) {
                _state.update { it.copy(stage = null, release = MachineRelease(u.version, null, false), belowMinimum = false, error = null, notice = "Updated to ${u.version}.") }
                repo.call { refreshShell() }
                return
            }
            if (u.failure != null) return _state.update { it.copy(stage = null) }
            u.stage?.let { stage -> _state.update { it.copy(stage = stage) } }
        }
        _state.update { it.copy(stage = null, error = "The update did not finish. Check the environment and try again.") }
    }

    fun refreshProviders() {
        if (_state.value.refreshing) return
        _state.update { it.copy(refreshing = true) }
        viewModelScope.launch {
            val done = api.post("/api/providers/refresh").getOrNull()?.ok == true
            readProviders()
            _state.update { it.copy(refreshing = false, said = if (done) Said.ProvidersRefreshed else Said.ActionFailed) }
        }
    }

    fun updateProvider(id: String) = viewModelScope.launch {
        val a = api.post("/api/providers/$id/update").getOrNull()
        machineUpdateRefusal((a?.status ?: 0).toUShort(), a?.body.orEmpty())?.let { why -> return@launch _state.update { it.copy(error = why) } }
        repeat(PROVIDER_CHECKS) {
            if (id !in (readUpdate()?.busyProviders ?: listOf(id))) return@launch readProviders()
            delay(500)
        }
    }

    fun heard() = _state.update { it.copy(said = null) }

    private companion object { const val LIMIT_NS = 180_000_000_000L; const val PROVIDER_CHECKS = 600 }
}
