package app.fondation.android.data

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import uniffi.fondation_client_core.*
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertTrue

private class MemStore : SecureStore {
    private val map = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

class FondationRepositoryTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private val store = MemStore()
    private val factoryCalls = AtomicInteger()
    private lateinit var observer: ClientObserver

    private val logs = java.util.concurrent.CopyOnWriteArrayList<String>()

    private fun makeRepo(factory: (ClientObserver) -> CoreClient) =
        FondationRepository(factory, scope, store, log = { logs.add(it) })

    private val repo = makeRepo { obs -> factoryCalls.incrementAndGet(); observer = obs; fake }

    @AfterTest fun tearDown() { scope.cancel() }

    private fun item(id: String) = TimelineItemView(id, 1uL, TimelineKind.Other, "t", false, false)

    private fun shell(name: String) = ShellView(name, emptyList(), emptyList(), 0uL)

    /** Delivers an event the way the core does: on a foreign thread, with client calls forbidden. */
    private fun deliver(event: ClientEvent) {
        val t = Thread {
            fake.inCallback.set(true)
            try { observer.onEvent(event) } finally { fake.inCallback.set(false) }
        }
        t.start(); t.join()
    }

    private fun <T> eventually(block: suspend () -> T): T = runBlocking { withTimeout(5000) { block() } }

    /** Forces the lazy client creation. */
    private fun init() { eventually { repo.call { connectionState() }.getOrThrow() } }

    @Test fun connectionEventUpdatesFlow() {
        init()
        deliver(ClientEvent.ConnectionStateChanged(ConnectionState.ONLINE))
        assertEquals(ConnectionState.ONLINE, repo.connection.value)
    }

    @Test fun shellChangedRereadsShell() {
        init()
        fake.shellValue = shell("mac")
        deliver(ClientEvent.ShellChanged)
        assertEquals("mac", eventually { repo.shell.first { it != null } }!!.environmentName)
    }

    @Test fun timelineDeltaRereadsOnlyThatThread() {
        init()
        val a = repo.timeline("a"); val b = repo.timeline("b")
        eventually { while (fake.timelineReads.size < 2) kotlinx.coroutines.delay(10) }
        fake.timelineReads.clear()
        fake.timelines["a"] = listOf(item("x"))
        deliver(ClientEvent.TimelineDelta("a"))
        assertEquals("x", eventually { a.first { it.isNotEmpty() } }.single().id)
        assertEquals(listOf("a"), fake.timelineReads.toList())
        assertTrue(b.value.isEmpty())
    }

    @Test fun approvalRequestedEmits() {
        init()
        val got = scope.async { repo.approvals.first() }
        Thread.sleep(100)
        deliver(ClientEvent.ApprovalRequested("t1", "r1"))
        assertEquals("t1" to "r1", eventually { got.await() })
    }

    @Test fun noticeEmits() {
        init()
        val got = scope.async { repo.notices.first() }
        Thread.sleep(100)
        deliver(ClientEvent.NoticePosted("hello"))
        assertEquals("hello", eventually { got.await() })
    }

    @Test fun busyServerErrorMapsToBusy() {
        fake.sendFailure = ClientException.Server(400u, "thread is busy: run in progress")
        val r = eventually { repo.call { sendMessage("t", "hi", SendOptions()) } }
        assertEquals(UiError.Busy, r.exceptionOrNull()!!.uiError)
    }

    @Test fun otherServerErrorKeepsCode() {
        fake.sendFailure = ClientException.Server(500u, "boom")
        val r = eventually { repo.call { sendMessage("t", "hi", SendOptions()) } }
        assertEquals(UiError.Server(500, "boom"), r.exceptionOrNull()!!.uiError)
    }

    @Test fun partialCreateMapsWithIds() {
        fake.createFailure = ClientException.PartialCreate("t9", "r9", "k9", "lost")
        val r = eventually { repo.call { createThread("p", "i", "x", null, SendOptions()) } }
        assertEquals(UiError.PartialCreate("t9", "r9", "k9"), r.exceptionOrNull()!!.uiError)
    }

    @Test fun simpleErrorsMap() {
        assertEquals(UiError.Unauthorized, ClientException.Unauthorized().toUiError())
        assertEquals(UiError.Revoked, ClientException.Revoked().toUiError())
        assertEquals(UiError.ThreadClosed, ClientException.ThreadClosed().toUiError())
        assertEquals(UiError.RootChanged, ClientException.RootChanged().toUiError())
        assertEquals(UiError.Network, ClientException.Network("n").toUiError())
        assertEquals(UiError.Trust("t"), ClientException.Trust("t").toUiError())
        assertIs<UiError.Other>(ClientException.InvalidState("s").toUiError())
    }

    @Test fun secondInitReusesClient() {
        init(); init()
        eventually { repo.call { shell() } }
        assertEquals(1, factoryCalls.get())
    }

    @Test fun observerDoesNotCallClientOnCallbackThread() {
        init()
        deliver(ClientEvent.ShellChanged)
        deliver(ClientEvent.TimelineDelta("a"))
        deliver(ClientEvent.ConnectionStateChanged(ConnectionState.ONLINE))
        Thread.sleep(300)
        assertTrue(fake.violations.isEmpty(), "client called from onEvent: ${fake.violations}")
    }

    @Test fun ensureStartedOnlyWithEndpoint() {
        repo.ensureStarted()
        Thread.sleep(300)
        assertEquals(0, fake.starts.get())
        assertEquals(0, factoryCalls.get())
        store.set("current_endpoint", "x")
        repo.ensureStarted()
        eventually { while (fake.starts.get() == 0) kotlinx.coroutines.delay(10) }
        assertEquals(1, fake.starts.get())
        assertEquals(1, fake.liveStarts.get())
    }

    @Test fun ensureStartedSurvivesStartFailure() {
        store.set("current_endpoint", "x")
        val broken = makeRepo { throw UnsatisfiedLinkError("no native lib") }
        val got = scope.async { broken.notices.first() }
        Thread.sleep(100)
        broken.ensureStarted()
        eventually { got.await() }
        assertTrue(logs.any { it.contains("start failed") })
    }

    @Test fun outOfOrderReadsKeepLatest() {
        init()
        val n = AtomicInteger()
        fake.shellImpl = {
            if (n.getAndIncrement() == 0) { Thread.sleep(300); shell("old") } else shell("new")
        }
        deliver(ClientEvent.ShellChanged)
        Thread.sleep(80)
        deliver(ClientEvent.ShellChanged)
        eventually { repo.shell.first { it?.environmentName == "new" } }
        Thread.sleep(700)
        assertEquals("new", repo.shell.value!!.environmentName)
    }

    @Test fun readFailureKeepsLastValueAndNotifies() {
        init()
        fake.shellImpl = { shell("good") }
        deliver(ClientEvent.ShellChanged)
        eventually { repo.shell.first { it != null } }
        val got = scope.async { repo.notices.first() }
        Thread.sleep(100)
        fake.shellImpl = { throw IllegalStateException("boom") }
        deliver(ClientEvent.ShellChanged)
        eventually { got.await() }
        assertEquals("good", repo.shell.value!!.environmentName)
        assertTrue(logs.any { it.contains("shell failed") })
    }

    @Test fun concurrentFirstUseCreatesOneClient() {
        val slow = makeRepo { obs -> factoryCalls.incrementAndGet(); observer = obs; Thread.sleep(200); fake }
        eventually {
            val a = scope.async { slow.call { connectionState() } }
            val b = scope.async { slow.call { connectionState() } }
            a.await().getOrThrow(); b.await().getOrThrow()
        }
        assertEquals(1, factoryCalls.get())
    }

    @Test fun hasRegisteredMachineReadsStoreOffMainThread() {
        assertEquals(false, eventually { repo.hasRegisteredMachine() })
        store.set("current_endpoint", "http://x")
        assertEquals(true, eventually { repo.hasRegisteredMachine() })
    }
}
