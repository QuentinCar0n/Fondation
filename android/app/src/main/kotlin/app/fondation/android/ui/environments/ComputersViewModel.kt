package app.fondation.android.ui.environments

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.fondation.android.BuildConfig
import app.fondation.android.data.DaemonApi
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.HostControl
import app.fondation.android.data.MachineBook
import app.fondation.android.data.PresenceState
import app.fondation.android.data.SavedMachine
import java.util.UUID
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.LinkedMachine
import uniffi.fondation_client_core.MachineDiagnosis
import uniffi.fondation_client_core.MachineHealth
import uniffi.fondation_client_core.MachineProbe
import uniffi.fondation_client_core.linkedMachines
import uniffi.fondation_client_core.machineDiagnosis
import uniffi.fondation_client_core.typedAddress

data class Trouble(val machineId: String, val attempts: Int, val traceId: String, val diagnosis: MachineDiagnosis)

data class LinkedRow(val machine: LinkedMachine, val answers: Boolean?)

data class ComputersState(val trouble: Trouble? = null, val linked: List<LinkedRow> = emptyList())

/** The Computers page: why the machine in use does not answer, and the ones linked to it. */
class ComputersViewModel(
    private val repo: FondationRepository, private val book: MachineBook, private val daemon: DaemonApi, private val presence: StateFlow<PresenceState>, val host: HostControl,
) : ViewModel() {
    private val _state = MutableStateFlow(ComputersState())
    val state: StateFlow<ComputersState> = _state.asStateFlow()

    /** Runs while the page is on screen. */
    suspend fun follow() = coroutineScope {
        launch {
            book.state.map { it.current to it.connected }.distinctUntilChanged().collectLatest { (m, connected) ->
                if (connected || m == null) _state.update { it.copy(trouble = null) }
                else if (m.hostId == null) probe(m)
            }
        }
        launch {
            book.state.map { it.chosen to it.connected }.distinctUntilChanged().collectLatest { (_, connected) ->
                if (connected) { host.refresh(); readLinks() } else { _state.update { it.copy(linked = emptyList()) }; host.refresh() }
            }
        }
    }

    private suspend fun health(address: String): MachineHealth = repo.call { machineHealth(address) }.getOrElse { MachineHealth(null, null, null, null) }

    private suspend fun probe(m: SavedMachine) {
        var attempts = 0
        val trace = UUID.randomUUID().toString().take(8)
        while (true) {
            val h = health(m.url)
            if (h.status?.toInt() == 200) return _state.update { it.copy(trouble = null) }
            attempts++
            val said = machineDiagnosis(
                MachineProbe(m.label, !presence.value.networkAvailable, h.status, h.error, attempts.toUInt(), trace, "Direct", BuildConfig.VERSION_NAME, h.version),
            )
            _state.update { it.copy(trouble = Trouble(m.id, attempts, trace, said)) }
            delay(PROBE_EVERY_MS)
        }
    }

    private suspend fun readLinks() {
        val answer = daemon.get("/api/peers").getOrNull()?.takeIf { it.ok } ?: return
        val list = runCatching { linkedMachines(answer.body) }.getOrNull() ?: return
        _state.update { it.copy(linked = list.map { m -> LinkedRow(m, null) }) }
        val rows = coroutineScope { list.map { m -> async { LinkedRow(m, health(m.address).status?.toInt() == 200) } }.awaitAll() }
        _state.update { it.copy(linked = rows) }
    }

    fun setPinned(m: SavedMachine, pinned: Boolean) { viewModelScope.launch { book.setPinned(m, pinned) } }

    /** True when the address was saved. */
    suspend fun saveAddress(m: SavedMachine, typed: String): Boolean {
        val url = typedAddress(typed) ?: return false
        return url == m.url || book.move(m, url)
    }

    private companion object { const val PROBE_EVERY_MS = 5_000L }
}
