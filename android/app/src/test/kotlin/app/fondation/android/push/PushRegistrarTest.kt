package app.fondation.android.push

import app.fondation.android.data.FakeCoreClient
import app.fondation.android.data.FondationRepository
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.PushPlatform
import uniffi.fondation_client_core.SecureStore
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

private class MemStore : SecureStore {
    private val map = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

class PushRegistrarTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val fake = FakeCoreClient()
    private val store = MemStore().also { it.set("account_session", "{}") }
    private val repo = FondationRepository({ fake }, scope, store)
    private val logs = CopyOnWriteArrayList<String>()
    @Volatile private var notificationsOn = true

    @BeforeTest fun attach() = runBlocking { repo.rememberConnectMachine("host_a") }
    @AfterTest fun tearDown() { scope.cancel() }

    private fun registrar(enabled: Boolean = true, token: String? = "tok1") =
        PushRegistrar(repo, { token }, { notificationsOn }, enabled, log = { logs.add(it) })

    private fun body(push: Boolean, device: String = "dev_android") = PushRegistrar.phoneRegistration(push, device)

    @Test fun registersTokenThenThePhoneWithTheMachine() = runBlocking {
        registrar().onConnected()
        assertEquals(listOf(Triple(PushPlatform.FCM, "tok1", false)), fake.pushCalls.toList())
        val (key, value) = fake.kvWrites.single()
        assertTrue(key.startsWith("notifications.devices."))
        assertEquals(36, key.removePrefix("notifications.devices.").length)
        assertEquals(
            """{"accountDeviceId":"dev_android","onlyWhenNeeded":true,"platform":"android","push":true,"pushTitles":false}""",
            value,
        )
    }

    @Test fun registersNewToken() = runBlocking {
        val r = registrar()
        r.onConnected()
        r.onNewToken("tok2")
        assertEquals(listOf("tok1", "tok2"), fake.pushCalls.map { it.second })
    }

    @Test fun doesNotReRegisterSameTokenAndDevice() = runBlocking {
        val r = registrar()
        r.onConnected()
        r.onConnected()
        r.onNewToken("tok1")
        // A restart (new registrar, same store) does not re-register the token either.
        registrar().onConnected()
        assertEquals(1, fake.pushCalls.size)
        // Another account device does.
        fake.deviceId = "dev_other"
        r.onConnected()
        assertEquals(2, fake.pushCalls.size)
    }

    @Test fun registersAgainAfterSignOutAndSignIn() = runBlocking {
        registrar().onConnected()
        repo.forgetAccount()
        repo.rememberConnectMachine("host_a")
        registrar().onConnected()
        assertEquals(2, fake.pushCalls.size)
    }

    @Test fun machineRegistrationIsWrittenWhenItsBodyChanges() = runBlocking {
        val r = registrar()
        r.onConnected()
        r.onConnected()
        assertEquals(1, fake.kvWrites.size)
        notificationsOn = false
        r.onConnected()
        assertEquals(listOf(body(true), body(false)), fake.kvWrites.map { it.second })
        // Another machine gets its own registration.
        repo.rememberConnectMachine("host_b")
        r.onConnected()
        assertEquals(3, fake.kvWrites.size)
    }

    @Test fun failedTokenRegistrationIsLoggedOnceAndTheMachineSeesNoPush() = runBlocking {
        fake.pushFailure = ClientException.Network("down")
        val r = registrar()
        r.onConnected()
        r.onConnected()
        assertEquals(1, logs.count { it.contains("push token registration failed") })
        assertEquals(body(false), fake.kvWrites.last().second)
        fake.pushFailure = null
        r.onConnected()
        assertEquals(body(true), fake.kvWrites.last().second)
    }

    @Test fun failedMachineRegistrationIsRetried() = runBlocking {
        fake.kvFailure = ClientException.Network("down")
        val r = registrar()
        r.onConnected()
        assertTrue(logs.any { it.contains("machine push registration failed") })
        fake.kvFailure = null
        r.onConnected()
        assertEquals(2, fake.kvWrites.size)
    }

    @Test fun localPairingOnlyGetsNoPush() = runBlocking {
        store.remove("account_session")
        registrar().onConnected()
        registrar().onNewToken("tok2")
        assertEquals(0, fake.pushCalls.size)
        assertEquals(0, fake.kvWrites.size)
    }

    @Test fun disabledDoesNothing() = runBlocking {
        val r = registrar(enabled = false)
        r.onConnected()
        r.onNewToken("tok9")
        assertEquals(0, fake.pushCalls.size)
        assertEquals(0, fake.kvWrites.size)
    }

    @Test fun registrationEscapesTheDeviceId() {
        assertEquals(
            """{"accountDeviceId":"a\"b\\c","onlyWhenNeeded":true,"platform":"android","push":false,"pushTitles":false}""",
            PushRegistrar.phoneRegistration(false, "a\"b\\c"),
        )
    }
}
