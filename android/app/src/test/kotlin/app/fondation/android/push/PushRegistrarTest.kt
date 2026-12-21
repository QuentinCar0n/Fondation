package app.fondation.android.push

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import uniffi.fondation_client_core.PushPlatform
import uniffi.fondation_client_core.SecureStore
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals

private class MemStore : SecureStore {
    private val map = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

class PushRegistrarTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private val store = MemStore().also { it.set("current_endpoint", "host-a") }
    private val repo = FondationRepository({ fake }, scope, store)

    @AfterTest fun tearDown() { scope.cancel() }

    private fun registrar(enabled: Boolean = true, token: String? = "tok1") =
        PushRegistrar(repo, { token }, enabled)

    @Test fun registersOnConnect() = runBlocking {
        registrar().onConnected()
        assertEquals(listOf(Triple(PushPlatform.FCM, "tok1", false)), fake.pushCalls.toList())
    }

    @Test fun registersNewToken() = runBlocking {
        val r = registrar()
        r.onConnected()
        r.onNewToken("tok2")
        assertEquals(listOf("tok1", "tok2"), fake.pushCalls.map { it.second })
    }

    @Test fun doesNotReRegisterSameToken() = runBlocking {
        val r = registrar()
        r.onConnected()
        r.onConnected()
        r.onNewToken("tok1")
        // A restart (new registrar, same store) does not re-register either.
        registrar().onConnected()
        assertEquals(1, fake.pushCalls.size)
        // A different machine does.
        store.set("current_endpoint", "host-b")
        r.onConnected()
        assertEquals(2, fake.pushCalls.size)
    }

    @Test fun disabledDoesNothing() = runBlocking {
        val r = registrar(enabled = false)
        r.onConnected()
        r.onNewToken("tok9")
        assertEquals(0, fake.pushCalls.size)
    }
}
