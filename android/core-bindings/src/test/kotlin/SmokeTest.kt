import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.LogLevel
import uniffi.fondation_client_core.Logger
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.SendOptions

private class MemStore : SecureStore {
    private val map = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = map[key]
    override fun set(key: String, value: String) { map[key] = value }
    override fun remove(key: String) { map.remove(key) }
}

private class Recorder : ClientObserver {
    val events = CopyOnWriteArrayList<ClientEvent>()
    override fun onEvent(event: ClientEvent) { events.add(event) }
}

private class NullLogger : Logger {
    override fun log(level: LogLevel, message: String) {}
}

class SmokeTest {
    private fun newClient(observer: ClientObserver, dir: String): FondationClient =
        FondationClient(dir, MemStore(), observer, NullLogger())

    @Test
    fun attachToNothingFailsWithNetworkAndReportsTheState() = runBlocking<Unit> {
        val observer = Recorder()
        val dir = Files.createTempDirectory("fondation-core-smoke")
        try {
            newClient(observer, dir.toString()).use { client -> check(client, observer) }
        } finally {
            dir.toFile().deleteRecursively()
        }
    }

    private suspend fun check(client: FondationClient, observer: Recorder) {
        val failure = assertFailsWith<ClientException.Network> {
            client.attach("http://127.0.0.1:1", null)
        }
        assertTrue(failure.detail.isNotEmpty(), "empty Network detail")

        // A failed attach leaves the client Offline; it was Offline already, so no event is due.
        // The transport stays installed (the client remains attached), so `start()` below runs
        // on it and retries the shell load.
        assertEquals(ConnectionState.OFFLINE, client.connectionState())

        // `start()` on the transport kept by the failed attach goes Connecting, then back
        // Offline once the connection fails: the observer callback crosses the FFI. Delivery is
        // asynchronous: poll with a deadline.
        client.start()
        val deadline = System.nanoTime() + 5_000_000_000L
        fun seen() = observer.events.any {
            it is ClientEvent.ConnectionStateChanged &&
                (it.state == ConnectionState.OFFLINE || it.state == ConnectionState.CONNECTING)
        }
        while (!seen() && System.nanoTime() < deadline) Thread.sleep(25)
        assertTrue(seen(), "no ConnectionStateChanged(Offline|Connecting): ${observer.events}")
        client.stop()
        assertEquals(ConnectionState.OFFLINE, client.connectionState())
    }

    // Compile-time check that the FFI of the earlier tasks is in the bindings; never run.
    @Suppress("unused")
    private suspend fun surface(c: FondationClient) {
        c.pair("fondation://pair")
        c.openThread("t")
        c.sendMessage("t", "hi", SendOptions())
        c.accountSignOut()
    }
}
