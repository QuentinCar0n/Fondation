package app.fondation.android.ui.home

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.UiError
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.ProjectView
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.ShellView
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

private class MemStore : SecureStore {
    private val map = HashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

@OptIn(ExperimentalCoroutinesApi::class)
class HomeViewModelTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient().apply {
        shellValue = ShellView("Mac", listOf(ProjectView("p1", "One", "/a"), ProjectView("p2", "Two", "/b")), emptyList(), 0uL)
    }
    private val repo = FondationRepository({ fake }, scope, MemStore())
    private val dispatcher = StandardTestDispatcher()
    private lateinit var vm: HomeViewModel

    @BeforeTest fun setUp() {
        Dispatchers.setMain(dispatcher)
        vm = HomeViewModel(repo)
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

    private fun TestScope.ready() {
        // The shell is read lazily on the first client use.
        scope.launch { repo.call { } }
        settle { vm.state.value.projects.size == 2 }
    }

    private fun TestScope.collectIds(): MutableList<String> {
        val ids = mutableListOf<String>()
        backgroundScope.launch { vm.openThread.collect { ids.add(it) } }
        advanceUntilIdle()
        return ids
    }

    @Test fun sendCreatesThreadAndEmitsId() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        vm.onProject("p2")
        vm.onDraft("hello")
        vm.send()
        settle { ids.isNotEmpty() }
        assertEquals(listOf("t"), ids)
        val call = fake.createCalls.single()
        assertEquals("p2", call.projectId)
        assertEquals("claude-default", call.provider)
        assertEquals("hello", call.text)
        assertEquals(null, call.threadId)
        assertNotNull(call.options.idempotencyKey)
        assertEquals("", vm.state.value.draft)
        assertTrue(!vm.state.value.sending)
    }

    @Test fun partialCreateOpensThread() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        fake.createFailure = ClientException.PartialCreate("tp", "rp", "kp", "send failed")
        vm.onDraft("hello")
        vm.send()
        settle { ids.isNotEmpty() }
        assertEquals(listOf("tp"), ids)
        assertEquals("", vm.state.value.draft)
        assertEquals(null, vm.state.value.error)
    }

    @Test fun retryAfterNetworkErrorReusesIdempotencyKey() = runTest(dispatcher) {
        ready()
        val ids = collectIds()
        fake.createFailure = ClientException.Network("down")
        vm.onDraft("hello")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        assertEquals(UiError.Network, vm.state.value.error)
        assertEquals("hello", vm.state.value.draft)
        fake.createFailure = null
        vm.send()
        settle { ids.isNotEmpty() }
        val keys = fake.createCalls.map { it.options.idempotencyKey }
        assertEquals(2, keys.size)
        assertNotNull(keys[0])
        assertEquals(keys[0], keys[1])
    }

    @Test fun editingDraftRenewsIdempotencyKey() = runTest(dispatcher) {
        ready()
        collectIds()
        fake.createFailure = ClientException.Network("down")
        vm.onDraft("hello")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        vm.onDraft("hello again")
        vm.send()
        settle { fake.createCalls.size == 2 && !vm.state.value.sending }
        val keys = fake.createCalls.map { it.options.idempotencyKey }
        assertNotEquals(keys[0], keys[1])
    }

    @Test fun emptyDraftDoesNotSend() = runTest(dispatcher) {
        ready()
        vm.onDraft("   ")
        vm.send()
        advanceUntilIdle()
        Thread.sleep(50)
        advanceUntilIdle()
        assertEquals(0, fake.createCalls.size)
        assertTrue(!vm.state.value.sending)
    }

    @Test fun changingProjectRenewsIdempotencyKey() = runTest(dispatcher) {
        ready()
        collectIds()
        fake.createFailure = ClientException.Network("down")
        vm.onDraft("hello")
        vm.send()
        settle { vm.state.value.error != null && !vm.state.value.sending }
        vm.onProject("p2")
        vm.send()
        settle { fake.createCalls.size == 2 && !vm.state.value.sending }
        val keys = fake.createCalls.map { it.options.idempotencyKey }
        assertNotEquals(keys[0], keys[1])
        assertEquals("p2", fake.createCalls[1].projectId)
    }

    @Test fun openThreadIsNotLostWithoutCollector() = runTest(dispatcher) {
        ready()
        vm.onDraft("hello")
        vm.send()
        settle { fake.createCalls.isNotEmpty() }
        // Let the send finish with nobody collecting openThread.
        Thread.sleep(200)
        advanceUntilIdle()
        val id = kotlinx.coroutines.runBlocking(Dispatchers.Default) {
            kotlinx.coroutines.withTimeout(5_000) { vm.openThread.first() }
        }
        assertEquals("t", id)
    }

    @Test fun draftEditedDuringSendIsKept() = runTest(dispatcher) {
        ready()
        collectIds()
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        fake.gate = gate
        vm.onDraft("hello")
        vm.send()
        settle { fake.createCalls.isNotEmpty() }
        vm.onDraft("hello and more")
        gate.complete(Unit)
        settle { !vm.state.value.sending }
        assertEquals("hello and more", vm.state.value.draft)
    }
}
