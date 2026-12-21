package app.fondation.android.data

import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.TimelineItemView
import uniffi.fondation_client_core.TimelineKind
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

private class RestartStore : SecureStore {
    val map = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

/** A process restart: a new repository and a new core client over the same secure store. */
class RepositoryRestartTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private val store = RestartStore()
    private lateinit var observer: ClientObserver
    private val repo = FondationRepository({ obs -> observer = obs; fake }, scope, store)

    @AfterTest fun tearDown() { scope.cancel() }

    private fun <T> eventually(block: suspend () -> T): T = runBlocking { withTimeout(5000) { block() } }
    private fun waitFor(cond: () -> Boolean) = eventually { while (!cond()) delay(10) }

    @Test fun relaunchWithEndpointAttachesBeforeStarting() {
        store.set("current_endpoint", "http://mac.lan:8000")
        repo.ensureStarted()
        waitFor { fake.starts.get() > 0 }
        // The fake, like the core, has no transport until attach: only an attached start is live.
        assertEquals(listOf("http://mac.lan:8000"), fake.attaches.toList())
        assertEquals(1, fake.liveStarts.get())
        assertEquals("lan:http://mac.lan:8000", repo.currentMachine())
    }

    @Test fun relaunchStartsEvenWhenTheFirstShellLoadFails() {
        store.set("current_endpoint", "http://mac.lan:8000")
        fake.attachFailure = ClientException.Network("down")
        repo.ensureStarted()
        waitFor { fake.starts.get() > 0 }
        assertEquals(1, fake.liveStarts.get())
    }

    @Test fun relaunchWithConnectMachineAttachesThroughConnect() {
        store.set("current_endpoint", "http://old.lan")
        store.set("app_connect_machine", "host_1")
        repo.ensureStarted()
        waitFor { fake.starts.get() > 0 }
        assertEquals(listOf("attach:host_1"), fake.accountCalls.toList())
        assertTrue(fake.attaches.isEmpty())
        assertEquals(1, fake.liveStarts.get())
        assertEquals("host_1", repo.attachedConnectMachine())
        assertTrue(eventually { repo.hasRegisteredMachine() })
    }

    @Test fun connectAttachRetriesOnNetworkErrors() {
        store.set("app_connect_machine", "host_1")
        var calls = 0
        fake.attachImpl = { if (calls++ == 0) throw ClientException.Network("offline") }
        repo.ensureStarted()
        eventually { withTimeout(4000) { while (fake.liveStarts.get() == 0) delay(20) } }
        assertEquals(2, fake.accountCalls.count { it == "attach:host_1" })
    }

    @Test fun connectAttachStopsAndNotifiesWhenSignedOut() {
        store.set("app_connect_machine", "host_1")
        fake.attachImpl = { throw ClientException.Unauthorized() }
        val got = scope.async { repo.notices.first() }
        repo.ensureStarted()
        assertEquals("Sign in again to reach your computer.", eventually { got.await() })
        assertEquals(0, fake.starts.get())
    }

    @Test fun nothingStoredStartsNothing() {
        repo.ensureStarted()
        Thread.sleep(200)
        assertEquals(0, fake.starts.get())
        assertFalse(eventually { repo.hasRegisteredMachine() })
    }

    @Test fun pairingForgetsTheConnectMachine() {
        store.set("app_connect_machine", "host_1")
        store.set("current_endpoint", "http://mac.lan")
        eventually { repo.rememberPairedMachine() }
        assertNull(store.get("app_connect_machine"))
        assertEquals("lan:http://mac.lan", repo.currentMachine())
    }

    @Test fun signOutForgetsConnectMachineAndPushRegistration() {
        eventually { repo.rememberConnectMachine("host_1") }
        store.set("push_registered", "tok|dev")
        eventually { repo.forgetAccount() }
        assertNull(store.get("app_connect_machine"))
        assertNull(store.get("push_registered"))
        assertNull(repo.currentMachine())
    }

    @Test fun finalStatesForgetPushRegistration() {
        for (state in listOf(ConnectionState.REVOKED, ConnectionState.SIGN_IN_REQUIRED, ConnectionState.ACCOUNT_ROOT_CHANGED)) {
            eventually { repo.call { connectionState() } }
            store.set("push_registered", "tok|dev")
            observer.onEvent(ClientEvent.ConnectionStateChanged(state))
            waitFor { store.get("push_registered") == null }
        }
        store.set("push_registered", "tok|dev")
        observer.onEvent(ClientEvent.ConnectionStateChanged(ConnectionState.OFFLINE))
        Thread.sleep(100)
        assertEquals("tok|dev", store.get("push_registered"))
    }

    @Test fun repeatedNoticeIsShownOnce() {
        eventually { repo.call { connectionState() } }
        observer.onEvent(ClientEvent.NoticePosted("same"))
        observer.onEvent(ClientEvent.NoticePosted("same"))
        observer.onEvent(ClientEvent.NoticePosted("other"))
        val got = eventually { listOf(repo.notices.first(), repo.notices.first()) }
        assertEquals(listOf("same", "other"), got)
    }

    @Test fun openingAnIdleThreadReadsItsTimeline() {
        val flow = repo.timeline("t1")
        waitFor { fake.timelineReads.size == 1 }
        // The core fills the page during openThread and announces no delta for it.
        fake.timelines["t1"] = listOf(TimelineItemView("i1", 1uL, TimelineKind.Other, "x", false, false))
        eventually { repo.openThread("t1").getOrThrow() }
        waitFor { flow.value.size == 1 }
    }

    @Test fun installIdIsStable() {
        val a = eventually { repo.installId() }
        val b = eventually { FondationRepository({ fake }, scope, store).installId() }
        assertEquals(a, b)
    }
}
