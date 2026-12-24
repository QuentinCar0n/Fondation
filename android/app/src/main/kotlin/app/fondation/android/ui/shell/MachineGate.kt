package app.fondation.android.ui.shell

import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ConnectionState

/** What stands before the app: nothing, the welcome of a first launch, or pairing again. */
sealed interface Gate {
    /** The secure store was not read yet. */
    data object Loading : Gate
    data object Open : Gate
    data object Welcome : Gate
    /** [reason]: the connection cannot come back by itself. */
    data class Pairing(val reason: ConnectionState?) : Gate
}

/** Final states of a connection: the user has to pair or sign in again. */
fun needsPairing(state: ConnectionState): Boolean = when (state) {
    ConnectionState.REVOKED, ConnectionState.SIGN_IN_REQUIRED, ConnectionState.ACCOUNT_ROOT_CHANGED, ConnectionState.INCOMPATIBLE -> true
    ConnectionState.OFFLINE, ConnectionState.CONNECTING, ConnectionState.ONLINE -> false
}

/** Why the user lands on pairing, one text per final state. */
fun pairingMessage(state: ConnectionState?): String? = when (state) {
    ConnectionState.REVOKED -> "This device was removed from your computer. Pair it again."
    ConnectionState.SIGN_IN_REQUIRED -> "Your session expired. Sign in again."
    ConnectionState.ACCOUNT_ROOT_CHANGED -> "The account of this computer changed. Pair it again."
    ConnectionState.INCOMPATIBLE -> "This app version is not compatible with your computer. Update the app or Fondation."
    ConnectionState.OFFLINE, ConnectionState.CONNECTING, ConnectionState.ONLINE, null -> null
}

/** [others]: the phone knows other machines. The app then stays open on a removed one, with an alert, so they can be chosen. */
class MachineGate(private val repo: FondationRepository, scope: CoroutineScope, private val others: () -> Boolean = { false }) {
    private val _state = MutableStateFlow<Gate>(Gate.Loading)
    val state: StateFlow<Gate> = _state.asStateFlow()

    init {
        scope.launch {
            _state.value = if (repo.hasRegisteredMachine()) Gate.Open else Gate.Welcome
            repo.connection.collect { if (needsPairing(it) && !others()) _state.value = Gate.Pairing(it) }
        }
    }

    fun paired() { _state.value = Gate.Open }
    /** The user left the machine on purpose (sign-out, or adding another one). */
    /** No machine is left. */
    fun leave() { _state.value = Gate.Welcome }
    fun pairAgain() { _state.value = Gate.Pairing(null) }
}
