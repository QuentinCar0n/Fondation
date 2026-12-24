package app.fondation.android.data

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionLevel
import uniffi.fondation_client_core.ConnectionPresence
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.ConnectionTrouble
import uniffi.fondation_client_core.ConnectionWords
import uniffi.fondation_client_core.classifyConnectionTrouble
import uniffi.fondation_client_core.connectionCause

/** Whether the phone has a network at all. */
fun networkPath(context: Context): Flow<Boolean> = callbackFlow {
    val manager = context.getSystemService(ConnectivityManager::class.java)
    trySend(manager.activeNetwork != null)
    val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) { trySend(true) }
        override fun onLost(network: Network) { trySend(false) }
    }
    manager.registerDefaultNetworkCallback(callback)
    awaitClose { manager.unregisterNetworkCallback(callback) }
}.distinctUntilChanged()

data class PresenceState(
    val level: ConnectionLevel = ConnectionLevel.CALM,
    /** `Reconnecting to Studio`. */
    val title: String? = null,
    /** One word, for a small mark beside a title. */
    val short: String? = null,
    /** Why, and what to do. */
    val cause: String = "",
    val machine: String = "",
    val connected: Boolean = false,
    /** For a moment after a drop that showed. */
    val backOnline: Boolean = false,
    /** No machine is chosen. */
    val unpaired: Boolean = false,
    val networkAvailable: Boolean = true,
)

/** The state of the connection as every screen says it: nothing for a short drop, then the same words everywhere. */
class Presence(
    private val repo: FondationRepository, private val book: StateFlow<MachineBookState>, private val network: Flow<Boolean>, private val device: String, scope: CoroutineScope,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val core by lazy { ConnectionPresence() }
    private val _state = MutableStateFlow(PresenceState())
    val state: StateFlow<PresenceState> = _state.asStateFlow()

    private data class Input(val connected: Boolean, val online: Boolean, val chosen: String?, val machine: String, val trouble: UiError?)

    init { scope.launch { follow() } }

    @OptIn(ExperimentalCoroutinesApi::class)
    private suspend fun follow() {
        val inputs = combine(repo.connection, network, repo.chosen, book, repo.trouble) { c, online, chosen, b, trouble ->
            Input(c == ConnectionState.ONLINE, online, chosen, b.current?.label ?: "your computer", trouble)
        }.distinctUntilChanged()
        var chosen: String? = null
        inputs.collectLatest { i ->
            // Another machine was chosen: its first seconds are not a drop of the last one.
            if (i.chosen != chosen) { chosen = i.chosen; core.update(true, i.online, now(), null); _state.update { it.copy(level = ConnectionLevel.CALM) } }
            core.update(i.connected || i.chosen == null, i.online, now(), null)
            val shown = _state.value.level != ConnectionLevel.CALM
            while (true) {
                val w = words(i.machine)
                _state.value = PresenceState(
                    w.level, w.title, w.short, connectionCause(trouble(i), i.online), i.machine, i.connected,
                    backOnline = i.connected && (shown || _state.value.backOnline), unpaired = i.chosen == null, networkAvailable = i.online,
                )
                if (_state.value.backOnline) { delay(BACK_ONLINE_MS); _state.update { it.copy(backOnline = false) } }
                val next = w.nextChangeMs ?: awaitCancellation()
                delay((next - now()).coerceAtLeast(50))
            }
        }
    }

    private fun words(machine: String): ConnectionWords = core.words(now(), machine, device)

    /** Time down so far, `0:12`. */
    fun clock(): String = words("").clock

    private fun trouble(i: Input): ConnectionTrouble? {
        val connect = i.chosen?.startsWith(FondationRepository.CONNECT_PREFIX) == true
        val failure = when (val t = i.trouble) {
            null -> null
            UiError.Network -> if (connect) "relay is offline" else "timed out"
            is UiError.Server -> if (connect && t.code < 500) "not reachable" else if (connect) "relay is offline" else t.detail
            is UiError.Trust -> t.detail
            is UiError.Other -> t.detail
            else -> null
        }
        return classifyConnectionTrouble(i.machine, i.online, failure.takeIf { connect }, failure.takeIf { !connect })
    }

    private companion object { const val BACK_ONLINE_MS = 1_600L }
}
