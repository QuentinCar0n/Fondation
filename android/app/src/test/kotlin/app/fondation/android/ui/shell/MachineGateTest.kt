package app.fondation.android.ui.shell

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.SecureStore

class MachineGateTest {
    private val terminal = listOf(
        ConnectionState.REVOKED, ConnectionState.SIGN_IN_REQUIRED, ConnectionState.ACCOUNT_ROOT_CHANGED, ConnectionState.INCOMPATIBLE,
    )

    @Test fun terminalStatesNeedPairingAndSayWhy() {
        for (s in terminal) {
            assertEquals(true, needsPairing(s), s.name)
            assertNotNull(pairingMessage(s), s.name)
        }
        assertEquals(terminal.size, terminal.mapNotNull { pairingMessage(it) }.toSet().size)
    }

    @Test fun onlineAndOfflineStay() {
        for (s in listOf(ConnectionState.ONLINE, ConnectionState.OFFLINE, ConnectionState.CONNECTING)) {
            assertFalse(needsPairing(s), s.name)
            assertNull(pairingMessage(s), s.name)
        }
    }

    private class Store(vararg pairs: Pair<String, String>) : SecureStore {
        private val map = mutableMapOf(*pairs)
        override fun get(key: String) = map[key]
        override fun set(key: String, value: String) { map[key] = value }
        override fun remove(key: String) { map.remove(key) }
    }

    private fun gate(store: Store, test: suspend (MachineGate, ClientObserver, FondationRepository) -> Unit) = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        lateinit var observer: ClientObserver
        val repo = FondationRepository({ observer = it; FakeCoreClient() }, scope, store)
        repo.call { }
        try { withTimeout(5_000) { test(MachineGate(repo, scope), observer, repo) } } finally { scope.cancel() }
    }

    @Test fun aFirstLaunchWelcomesAndPairingOpensTheApp() = gate(Store()) { gate, _, _ ->
        gate.state.first { it == Gate.Welcome }
        gate.paired()
        assertEquals(Gate.Open, gate.state.value)
    }

    @Test fun aKnownMachineOpensTheAppUntilItRefusesTheDevice() = gate(Store("current_endpoint" to "http://x")) { gate, observer, _ ->
        gate.state.first { it == Gate.Open }
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.REVOKED))
        gate.state.first { it == Gate.Pairing(ConnectionState.REVOKED) }
        gate.paired()
        // The same final state is not news: only a new one closes the app again.
        assertEquals(Gate.Open, gate.state.value)
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.ONLINE))
        assertEquals(Gate.Open, gate.state.value)
    }
}
