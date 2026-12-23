package app.fondation.android.ui.machine

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.ui.shell.Route
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

private class Store : SecureStore {
    val map = HashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

@OptIn(ExperimentalCoroutinesApi::class)
class MachineViewModelTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val store = Store().apply { set("account_session", "s") }
    private val fake = FakeCoreClient().apply {
        state = ConnectionState.ONLINE
        shellValue = ShellView("My Mac", emptyList(), emptyList(), 0uL)
    }
    private val repo = FondationRepository({ fake }, scope, store)
    private val dispatcher = StandardTestDispatcher()
    private lateinit var vm: MachineViewModel

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        vm = MachineViewModel(repo)
    }

    @AfterTest fun tearDown() { Dispatchers.resetMain(); scope.cancel() }

    private fun TestScope.settle(cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            advanceUntilIdle()
            check(System.nanoTime() < end) { "condition not reached, state=${vm.state.value}" }
            if (!cond()) Thread.sleep(5)
        }
    }

    @Test fun stateShowsMachineConnectionAndAccount() = runTest(dispatcher) {
        scope.launch { repo.call { } }
        settle { vm.state.value.machineName == "My Mac" && vm.state.value.signedIn }
        assertEquals(ConnectionState.ONLINE, vm.state.value.connection)
    }

    @Test fun signOutCallsCoreAndRoutes() = runTest(dispatcher) {
        val routes = mutableListOf<Route>()
        backgroundScope.launch { vm.navigate.collect { routes.add(it) } }
        advanceUntilIdle()
        vm.signOut()
        settle { routes.isNotEmpty() }
        assertEquals(listOf<Route>(Route.Pairing()), routes)
        assertTrue("signout" in fake.accountCalls)
    }
}
