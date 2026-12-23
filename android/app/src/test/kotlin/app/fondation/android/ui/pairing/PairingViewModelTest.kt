package app.fondation.android.ui.pairing

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import uniffi.fondation_client_core.SecureStore
import app.fondation.android.data.UiError
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import app.fondation.android.support.endViewModels
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.MachineView
import uniffi.fondation_client_core.PairOutcome
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertTrue

private class MemStore : SecureStore {
    private val map = HashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

@OptIn(ExperimentalCoroutinesApi::class)
class PairingViewModelTest {
    private val url = "https://account.example.invalid"
    private val link = "fondation://pair?env=e&endpoint=https%3A%2F%2Fmac.example.invalid#secret=s"
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private val repo = FondationRepository({ fake }, scope, MemStore())
    private val dispatcher = StandardTestDispatcher()
    private lateinit var vm: PairingViewModel

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        vm = PairingViewModel(repo, url, deviceName = "Pixel Test")
    }

    @AfterTest fun tearDown() = endViewModels(dispatcher, scope, listOf(vm))

    /** Advances virtual time, and waits for real IO work of the repository, until [cond] holds. */
    private fun TestScope.settle(cond: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000L
        while (!cond()) {
            advanceUntilIdle()
            check(System.nanoTime() < end) { "condition not reached, state=${vm.state.value}" }
            if (!cond()) Thread.sleep(5)
        }
    }

    @Test fun pairedLinkStartsAndGoesDone() = runTest(dispatcher) {
        vm.onLink(link)
        settle { vm.state.value == PairingState.Done }
        assertEquals(listOf(link), fake.pairLinks.toList())
        assertEquals(1, fake.starts.get())
    }

    @Test fun pendingApprovalPollsUntilPaired() = runTest(dispatcher) {
        fake.pairImpl = { PairOutcome.PendingApproval("req", "1234") }
        // The computer answers once the code was on screen: else the whole pairing can pass between two looks.
        val seen = CompletableDeferred<Unit>()
        fake.resumeImpl = {
            seen.await()
            if (fake.resumeCalls.get() < 3) PairOutcome.PendingApproval("req", "1234") else PairOutcome.Paired("c")
        }
        vm.onLink(link)
        settle { vm.state.value == PairingState.WaitingApproval("1234") }
        seen.complete(Unit)
        settle { vm.state.value == PairingState.Done }
        assertEquals(3, fake.resumeCalls.get())
        assertEquals(1, fake.starts.get())
    }

    @Test fun pendingApprovalTimesOutAfterTwoMinutes() = runTest(dispatcher) {
        fake.pairImpl = { PairOutcome.PendingApproval("req", "1234") }
        fake.resumeImpl = { PairOutcome.PendingApproval("req", "1234") }
        vm.onLink(link)
        settle { vm.state.value is PairingState.Failed }
        assertEquals(UiError.Other("timeout"), (vm.state.value as PairingState.Failed).error)
        assertEquals(60, fake.resumeCalls.get())
        assertEquals(120_000L, testScheduler.currentTime)
        assertEquals(0, fake.starts.get())
    }

    @Test fun emailFlowRequestsCodeThenListsMachines() = runTest(dispatcher) {
        fake.machines = listOf(MachineView("m1", "Mac", true))
        vm.onEmail("a@fondation-test.invalid")
        settle { vm.state.value == PairingState.EmailCodeSent("a@fondation-test.invalid") }
        vm.onEmailCode("123456")
        settle { vm.state.value is PairingState.ChooseMachine }
        assertEquals(listOf(MachineView("m1", "Mac", true)), (vm.state.value as PairingState.ChooseMachine).machines)
        assertEquals(
            listOf(
                "code:$url:a@fondation-test.invalid",
                "signin:$url:a@fondation-test.invalid:123456:Pixel Test",
                "machines",
            ),
            fake.accountCalls.toList(),
        )
    }

    @Test fun machineChoiceAttachesAndStarts() = runTest(dispatcher) {
        vm.onMachine("m1")
        settle { vm.state.value == PairingState.Done }
        assertEquals(listOf("attach:m1"), fake.accountCalls.toList())
        assertEquals(1, fake.starts.get())
    }

    @Test fun networkErrorShowsFailedAndAllowsRetry() = runTest(dispatcher) {
        fake.pairImpl = { throw ClientException.Network("down") }
        vm.onLink(link)
        settle { vm.state.value is PairingState.Failed }
        assertEquals(UiError.Network, (vm.state.value as PairingState.Failed).error)
        fake.pairImpl = { PairOutcome.Paired("c") }
        vm.onLink(link)
        settle { vm.state.value == PairingState.Done }
        assertEquals(2, fake.pairLinks.size)
    }

    @Test fun nonPairQrValueIsIgnored() = runTest(dispatcher) {
        vm.onLink("https://example.com/other")
        advanceUntilIdle()
        assertEquals(PairingState.Idle, vm.state.value)
        assertTrue(fake.pairLinks.isEmpty())
    }

    @Test fun twoOnLinkCallsIssueOnePair() = runTest(dispatcher) {
        fake.pairImpl = { PairOutcome.PendingApproval("req", "1234") }
        val seen = CompletableDeferred<Unit>()
        fake.resumeImpl = { seen.await(); PairOutcome.PendingApproval("req", "1234") }
        vm.onLink(link)
        vm.onLink(link)
        settle { vm.state.value == PairingState.WaitingApproval("1234") }
        seen.complete(Unit)
        assertEquals(1, fake.pairLinks.size)
    }

    @Test fun scanDuringWaitingApprovalDoesNotRestartPairing() = runTest(dispatcher) {
        fake.pairImpl = { PairOutcome.PendingApproval("req", "1234") }
        val seen = CompletableDeferred<Unit>()
        fake.resumeImpl = { seen.await(); PairOutcome.PendingApproval("req", "1234") }
        vm.onLink(link)
        settle { vm.state.value == PairingState.WaitingApproval("1234") }
        seen.complete(Unit)
        vm.onLink(link)
        vm.onCode(link)
        settle { vm.state.value is PairingState.Failed }
        assertEquals(1, fake.pairLinks.size)
        assertEquals(60, fake.resumeCalls.get())
        assertEquals(120_000L, testScheduler.currentTime)
    }

    @Test fun linkWithoutQueryIsNotAPairLink() = runTest(dispatcher) {
        vm.onLink("fondation://pairing-evil")
        advanceUntilIdle()
        assertEquals(PairingState.Idle, vm.state.value)
        assertTrue(fake.pairLinks.isEmpty())
    }

    @Test fun attachFailureKeepsMachineList() = runTest(dispatcher) {
        val machines = listOf(MachineView("m1", "Mac", true))
        fake.machines = machines
        vm.onEmail("a@fondation-test.invalid")
        settle { vm.state.value is PairingState.EmailCodeSent }
        vm.onEmailCode("123456")
        settle { vm.state.value is PairingState.ChooseMachine }
        fake.attachImpl = { throw ClientException.Network("down") }
        vm.onMachine("m1")
        settle { (vm.state.value as? PairingState.ChooseMachine)?.error != null }
        assertEquals(PairingState.ChooseMachine(machines, UiError.Network), vm.state.value)
    }
}
