import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.ClientEvent
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.ClientObserver
import uniffi.fondation_client_core.ConnectionState
import uniffi.fondation_client_core.FondationClient
import uniffi.fondation_client_core.LogLevel
import uniffi.fondation_client_core.Logger
import uniffi.fondation_client_core.QueryItem
import uniffi.fondation_client_core.RequestBody
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.RequestOptions
import uniffi.fondation_client_core.SecureStore
import uniffi.fondation_client_core.SendOptions
import uniffi.fondation_client_core.SlowRule
import uniffi.fondation_client_core.SocketMessage
import uniffi.fondation_client_core.SocketObserver
import uniffi.fondation_client_core.SocketOptions
import uniffi.fondation_client_core.SocketState
import uniffi.fondation_client_core.Transfer
import uniffi.fondation_client_core.TransferObserver
import uniffi.fondation_client_core.TransferPhase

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

    @Test
    fun genericCallsBytesAndSocketsCrossTheFfi() = runBlocking<Unit> {
        val observer = Recorder()
        val dir = Files.createTempDirectory("fondation-core-generic")
        FakeDaemon().use { daemon ->
            try {
                newClient(observer, dir.toString()).use { client ->
                    client.attach(daemon.url, "0123456789abcdef")
                    assertEquals("Fake", client.shell()?.environment?.name)
                    jsonCalls(client)
                    byteCalls(client, dir)
                    socket(client)
                    threads(client, dir)
                }
            } finally {
                dir.toFile().deleteRecursively()
            }
        }
    }

    private suspend fun jsonCalls(client: FondationClient) {
        val query = listOf(QueryItem("q", "a b&c"))
        val echo = client.request(RequestMethod.POST, "/api/echo", query, "{\"x\":\"é\"}", RequestOptions())
        assertEquals(200.toUShort(), echo.status)
        assertEquals("{\"x\":\"é\"}", echo.bodyJson)
        assertEquals(null, echo.bodyText)
        val refusal = assertFailsWith<ClientException.Server> {
            client.request(RequestMethod.GET, "/api/refuse", emptyList(), null, RequestOptions())
        }
        assertEquals("busy", refusal.detail)
        val any = client.request(RequestMethod.GET, "/api/refuse", emptyList(), null, RequestOptions(anyStatus = true))
        assertEquals("busy", any.bodyText)
        assertFailsWith<ClientException.Server> {
            client.request(RequestMethod.GET, "/api/../x", emptyList(), null, RequestOptions())
        }
    }

    private class Progress(val onStep: (TransferPhase, ULong) -> Unit) : TransferObserver {
        override fun onProgress(phase: TransferPhase, done: ULong, total: ULong?) = onStep(phase, done)
    }

    private suspend fun byteCalls(client: FondationClient, dir: Path) {
        val source = dir.resolve("up.bin")
        Files.write(source, ByteArray(200_000) { (it % 251).toByte() })
        val steps = CopyOnWriteArrayList<Pair<TransferPhase, ULong>>()
        val up = client.requestBytes(
            RequestMethod.POST, "/api/echo", emptyList(),
            RequestBody.File("application/octet-stream", source.toString()),
            BytesOptions(), Transfer(Progress { p, n -> steps.add(p to n) }),
        )
        assertTrue(up.data.contentEquals(Files.readAllBytes(source)), "the bytes come back")
        assertTrue(steps.contains(TransferPhase.SENDING to 200_000uL), "$steps")
        val file = client.requestBytes(
            RequestMethod.GET, "/api/big", emptyList(), null,
            BytesOptions(folder = dir.resolve("down").toString()), null,
        )
        assertEquals(null, file.data)
        assertEquals(FakeDaemon.BIG.toLong(), Files.size(Path.of(file.filePath!!)))
        val cancelled = Transfer(null)
        cancelled.cancel()
        assertFailsWith<ClientException.Cancelled> {
            client.requestBytes(RequestMethod.GET, "/api/big", emptyList(), null, BytesOptions(), cancelled)
        }
    }

    private suspend fun socket(client: FondationClient) {
        val messages = CopyOnWriteArrayList<SocketMessage>()
        val closed = CompletableDeferred<UShort?>()
        val observer = object : SocketObserver {
            override fun onMessage(message: SocketMessage) { messages.add(message) }
            override fun onClosed(code: UShort?, reason: String) { closed.complete(code) }
        }
        client.openSocket("/api/ws", emptyList(), SocketOptions(slowRule = SlowRule.WAIT), observer).use { s ->
            s.sendText("ping")
            // The server repeats the message, then closes with its own code.
            assertEquals(4001.toUShort(), withTimeout(10_000) { closed.await() })
            assertEquals(SocketState.CLOSED, s.state())
        }
        assertEquals(listOf<SocketMessage>(SocketMessage.Text("ping")), messages.toList())
    }

    private suspend fun threads(client: FondationClient, dir: Path) {
        client.subscribeEvents(listOf("bot.*"))
        client.markThreadUnread("t")
        assertTrue(client.isThreadUnread("t", 1uL))
        assertTrue(client.openThreads().isEmpty())
        assertEquals(null, client.threadPage("t"))
        assertFailsWith<ClientException.ThreadClosed> { client.loadEarlier("t") }
        // An empty folder names no daemon on this port.
        assertFailsWith<ClientException.InvalidState> { client.attachLocal(7480u, dir.toString()) }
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
