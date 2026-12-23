package app.fondation.android.ui.pairing

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.MachineView
import uniffi.fondation_client_core.SecureStore
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNull

private class ConnectStore : SecureStore {
    val map = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

/** Connect sign-in of a device that is not the account's first, and what pairing remembers. */
@OptIn(ExperimentalCoroutinesApi::class)
class ConnectPairingTest {
    private val url = "https://account.example.invalid"
    private val link = "fondation://pair?env=e&endpoint=https%3A%2F%2Fmac.example.invalid#secret=s"
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private val store = ConnectStore()
    private val repo = FondationRepository({ fake }, scope, store)
    private val dispatcher = StandardTestDispatcher()
    private lateinit var vm: PairingViewModel

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        vm = PairingViewModel(repo, url, deviceName = "Pixel Test")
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

    private fun TestScope.signIn() {
        vm.onEmail("me@example.invalid")
        settle { vm.state.value is PairingState.EmailCodeSent }
        vm.onEmailCode("123456")
    }

    @Test fun pendingDeviceWaitsForApprovalThenListsMachines() = runTest(dispatcher) {
        val machines = listOf(MachineView("m1", "Mac", true))
        val calls = AtomicInteger()
        fake.pending = true
        fake.approvalCode = "AAAA-BBBB"
        val seen = CompletableDeferred<Unit>()
        fake.machinesImpl = {
            // Approved only once the code was on screen.
            if (calls.get() > 0) seen.await()
            if (calls.getAndIncrement() < 2) throw ClientException.Server(403u, "Approve this device from a device already signed in.")
            fake.pending = false
            machines
        }
        signIn()
        settle { vm.state.value is PairingState.WaitingDeviceApproval }
        assertEquals(PairingState.WaitingDeviceApproval("AAAA-BBBB"), vm.state.value)
        seen.complete(Unit)
        settle { vm.state.value is PairingState.ChooseMachine }
        assertEquals(PairingState.ChooseMachine(machines), vm.state.value)
    }

    @Test fun checkNowAsksAgainAtOnce() = runTest(dispatcher) {
        fake.pending = true
        fake.machinesImpl = { if (fake.pending) throw ClientException.Server(403u, "Approve it.") else emptyList() }
        signIn()
        settle { vm.state.value is PairingState.WaitingDeviceApproval }
        fake.pending = false
        vm.onCheckApproval()
        settle { vm.state.value is PairingState.ChooseMachine }
    }

    @Test fun approvedDeviceErrorIsAFailure() = runTest(dispatcher) {
        fake.machinesImpl = { throw ClientException.Server(500u, "boom") }
        signIn()
        settle { vm.state.value is PairingState.Failed }
    }

    @Test fun nobodyApprovesInTime() = runTest(dispatcher) {
        fake.pending = true
        fake.machinesImpl = { throw ClientException.Server(403u, "Approve it.") }
        signIn()
        settle { vm.state.value is PairingState.Failed }
        assertIs<PairingState.Failed>(vm.state.value)
        assertEquals(PairingViewModel.MAX_POLLS + 1, fake.accountCalls.count { it == "machines" })
    }

    @Test fun connectMachineIsRememberedForTheNextLaunch() = runTest(dispatcher) {
        fake.machines = listOf(MachineView("m1", "Mac", true))
        signIn()
        settle { vm.state.value is PairingState.ChooseMachine }
        vm.onMachine("m1")
        settle { vm.state.value == PairingState.Done }
        assertEquals("m1", store.get("app_connect_machine"))
        assertEquals("connect:m1", repo.currentMachine())
    }

    @Test fun localPairingReplacesTheConnectMachine() = runTest(dispatcher) {
        store.set("app_connect_machine", "m1")
        store.set("current_endpoint", "https://mac.example.invalid")
        vm.onLink(link)
        settle { vm.state.value == PairingState.Done }
        assertNull(store.get("app_connect_machine"))
        assertEquals("lan:https://mac.example.invalid", repo.currentMachine())
    }
}
