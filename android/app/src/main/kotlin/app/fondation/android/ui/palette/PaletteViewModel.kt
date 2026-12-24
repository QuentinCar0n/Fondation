package app.fondation.android.ui.palette

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.SettingsStore
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.commandPaletteSearchesMessages
import uniffi.fondation_client_core.isAdvancedMode

data class PaletteState(
    val query: String = "",
    val results: List<PaletteItem> = emptyList(),
    val selected: Int = 0,
    val searching: Boolean = false,
    val searchFailed: Boolean = false,
)

/** Query, selection and message search of the command palette. One per opening. */
class PaletteViewModel(
    repo: FondationRepository,
    private val settings: SettingsStore,
    private val api: DaemonApi,
    private val openThreadId: String?,
) : ViewModel() {
    private data class Local(val query: String = "", val selected: Int = 0, val hits: List<MessageHit> = emptyList(), val searching: Boolean = false, val failed: Boolean = false)

    private val local = MutableStateFlow(Local())
    private var search: Job? = null

    val state: StateFlow<PaletteState> = combine(repo.shell, settings.revision, local, repo.connection) { shell, _, l, connection ->
        val context = PaletteContext(shell, isAdvancedMode(settings.state), settings.bool(SettingKeys.GROUP_BY_PROJECT), openThreadId, canTriage = connection == ConnectionState.ONLINE && shell?.environment?.capabilities?.contains("triage") == true)
        val results = paletteResults(l.query, context, l.hits)
        PaletteState(l.query, results, l.selected.coerceIn(0, (results.size - 1).coerceAtLeast(0)), l.searching, l.failed)
    }.stateIn(viewModelScope, SharingStarted.Eagerly, PaletteState())

    fun onQuery(text: String) {
        val asks = commandPaletteSearchesMessages(text)
        local.update { it.copy(query = text, selected = 0, searching = asks, failed = false, hits = if (asks) it.hits else emptyList()) }
        search?.cancel()
        if (asks) search = viewModelScope.launch { searchMessages(text.trim()) }
    }

    /** Arrow keys: past the end, the other end. */
    fun move(by: Int) {
        val count = state.value.results.size
        if (count > 0) local.update { it.copy(selected = Math.floorMod(state.value.selected + by, count)) }
    }

    fun toggleGrouping() = settings.set(SettingKeys.GROUP_BY_PROJECT, !settings.bool(SettingKeys.GROUP_BY_PROJECT))

    private suspend fun searchMessages(query: String) {
        delay(DEBOUNCE_MS)
        val hits = api.get("/api/search", mapOf("q" to query)).mapCatching { answer ->
            check(answer.ok) { "status ${answer.status}" }
            json.decodeFromString<List<Hit>>(answer.body).map { MessageHit(it.threadId, it.snippet, it.source) }
        }
        local.update { it.copy(hits = hits.getOrDefault(emptyList()), searching = false, failed = hits.isFailure) }
    }

    @Serializable
    private data class Hit(@SerialName("thread_id") val threadId: String, val snippet: String = "", val source: String? = null)

    companion object {
        const val DEBOUNCE_MS = 200L
        private val json = Json { ignoreUnknownKeys = true }
    }
}
