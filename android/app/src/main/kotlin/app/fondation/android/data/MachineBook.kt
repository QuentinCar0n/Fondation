package app.fondation.android.data

import app.fondation.android.data.FondationRepository.Companion.CONNECT_PREFIX
import app.fondation.android.data.FondationRepository.Companion.LAN_PREFIX
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.SettingValue
import uniffi.fondation_client_core.machineDisplayName

/** A computer of the Computers page. [url]: its address, or `connect:<machine id>` through Fondation Connect. */
@Serializable
data class SavedMachine(val id: String, val label: String, val url: String, val pinned: Boolean = false) {
    /** The machine of the account, when it is reached through Fondation Connect. */
    val hostId: String? get() = if (url.startsWith(CONNECT_PREFIX)) url.removePrefix(CONNECT_PREFIX) else null
    /** As [FondationRepository.chosen] names it. */
    val key: String get() = if (hostId != null) url else LAN_PREFIX + url
    /** `192.168.1.20:7433`, or the name of the service. */
    val via: String get() = if (hostId != null) CONNECT_NAME else url.substringAfter("://")
}

const val CONNECT_NAME = "Fondation Connect"

data class MachineBookState(val saved: List<SavedMachine> = emptyList(), val chosen: String? = null, val connected: Boolean = false, val error: String? = null) {
    val current: SavedMachine? get() = saved.firstOrNull { it.key == chosen }
    fun isCurrent(m: SavedMachine) = m.key == chosen
    fun isConnected(m: SavedMachine) = connected && isCurrent(m)
    val pinned: List<SavedMachine> get() = saved.filter { it.pinned }
    val others: List<SavedMachine> get() = saved.filter { !it.pinned }
}

/** The computers saved on this phone. The one in use is always in the list, under the name it gives itself. */
class MachineBook(private val repo: FondationRepository, private val settings: Deferred<SettingsStore>, private val scope: CoroutineScope) {
    private val _state = MutableStateFlow(MachineBookState())
    val state: StateFlow<MachineBookState> = _state.asStateFlow()
    private val lock = Mutex()

    init {
        scope.launch {
            val store = settings.await()
            edit(save = false) { read(store) }
            // Machines paired before there was a list.
            val paired = repo.call { pairedMachines() }.getOrDefault(emptyList())
            edit { list -> paired.fold(list) { l, m -> l.with(SavedMachine(newId(), hostOf(m.endpoint), m.endpoint)) } }
            combine(repo.chosen, repo.connection, repo.shell) { chosen, connection, shell ->
                Triple(chosen, connection == ConnectionState.ONLINE, shell?.environmentName?.ifBlank { null })
            }.distinctUntilChanged().collect { (chosen, connected, name) ->
                _state.value = _state.value.copy(chosen = chosen, connected = connected)
                // The name of a cached machine must not rename another one: only while it answers.
                if (chosen != null) edit { it.named(chosen, name.takeIf { connected }) }
            }
        }
    }

    private fun List<SavedMachine>.with(m: SavedMachine) = if (any { it.key == m.key }) this else this + m

    private fun List<SavedMachine>.named(key: String, name: String?): List<SavedMachine> {
        val found = firstOrNull { it.key == key }
        if (found == null) {
            val url = if (key.startsWith(CONNECT_PREFIX)) key else key.removePrefix(LAN_PREFIX)
            return this + SavedMachine(newId(), name ?: hostOf(url), url)
        }
        return if (name == null || found.label == name) this else map { if (it === found) it.copy(label = name) else it }
    }

    private fun read(store: SettingsStore): List<SavedMachine> {
        val raw = (store.state.setting(KEY) as? SettingValue.Json)?.value ?: return emptyList()
        return try {
            json.decodeFromString(raw)
        } catch (e: IllegalArgumentException) {
            _state.value = _state.value.copy(error = "Could not decode the local connection catalog: ${e.message?.lineSequence()?.first()}")
            emptyList()
        }
    }

    private suspend fun edit(save: Boolean = true, change: (List<SavedMachine>) -> List<SavedMachine>) = lock.withLock {
        val before = _state.value.saved
        val after = change(before)
        if (after == before) return@withLock
        if (!save) { _state.value = _state.value.copy(saved = after); return@withLock }
        val store = settings.await()
        val kept = store.save(KEY) { store.state.setSetting(KEY, SettingValue.Json(json.encodeToString(after))) }
        _state.value = _state.value.copy(saved = after, error = if (kept) null else "Could not encode the local connection catalog: the phone refused to save it")
    }

    /** Adds a machine of the account under its name. An address is in the list once. */
    suspend fun add(url: String, label: String) = edit { it.with(SavedMachine(newId(), label, url)) }
    suspend fun setPinned(m: SavedMachine, pinned: Boolean) = edit { l -> l.map { if (it.id == m.id) it.copy(pinned = pinned) else it } }

    /** Works with this machine from now on. False: the phone has to be paired there first. */
    suspend fun use(m: SavedMachine): Boolean = repo.use(m.key)

    /** The machine answers at another address now. False: another saved machine is there. */
    suspend fun move(m: SavedMachine, url: String): Boolean {
        if (m.hostId != null || _state.value.saved.any { it.id != m.id && it.url == url }) return false
        val current = _state.value.isCurrent(m)
        if (!repo.call { movePairedMachine(m.url, url) }.getOrDefault(false)) return false
        edit { l -> l.map { if (it.id == m.id) it.copy(url = url) else it } }
        if (current) repo.use(LAN_PREFIX + url)
        return true
    }

    /** Forgets the machine and what the phone kept of it. */
    suspend fun remove(m: SavedMachine) {
        repo.forget(m.key)
        edit { l -> l.filter { it.id != m.id } }
    }

    private fun newId() = UUID.randomUUID().toString()

    /** Never an address of this phone, and never the id of a machine of the account. */
    private fun hostOf(url: String) = if (url.startsWith(CONNECT_PREFIX)) CONNECT_NAME else machineDisplayName(url.substringAfter("://").substringBefore('/').substringBeforeLast(':'), null)

    private companion object {
        const val KEY = "fondation.mobile.environments"
        val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    }
}
