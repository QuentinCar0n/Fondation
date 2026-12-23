import java.io.BufferedInputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.util.Base64
import kotlin.concurrent.thread

/** Just enough HTTP and WebSocket to answer the core: one request per connection. */
class FakeDaemon : AutoCloseable {
    private val server = ServerSocket(0, 50, InetAddress.getLoopbackAddress())
    val url = "http://127.0.0.1:${server.localPort}"

    init {
        thread(isDaemon = true) {
            while (true) {
                val socket = runCatching { server.accept() }.getOrNull() ?: return@thread
                thread(isDaemon = true) { runCatching { socket.use(::serve) } }
            }
        }
    }

    private fun serve(socket: Socket) {
        val input = BufferedInputStream(socket.getInputStream())
        val out = socket.getOutputStream()
        val head = generateSequence { line(input) }.takeWhile { it.isNotEmpty() }.toList()
        fun header(name: String) =
            head.firstOrNull { it.startsWith("$name:", ignoreCase = true) }?.substringAfter(':')?.trim()
        val target = head.first().split(' ')[1]
        val body = input.readNBytes(header("content-length")?.toInt() ?: 0)
        when (target.substringBefore('?')) {
            "/api/shell" -> answer(out, "200 OK", SHELL.toByteArray())
            "/api/echo" -> answer(out, "200 OK", body)
            "/api/big" -> answer(out, "200 OK", ByteArray(BIG))
            "/api/refuse" -> answer(out, "409 Conflict", "busy".toByteArray())
            "/api/ws" -> webSocket(input, out, header("sec-websocket-key")!!)
            else -> answer(out, "404 Not Found", ByteArray(0))
        }
    }

    private fun answer(out: OutputStream, status: String, body: ByteArray) {
        out.write("HTTP/1.1 $status\r\ncontent-length: ${body.size}\r\nconnection: close\r\n\r\n".toByteArray())
        out.write(body)
        out.flush()
    }

    /** Repeats the first message (a short text), then closes with 4001. */
    private fun webSocket(input: InputStream, out: OutputStream, key: String) {
        val sum = MessageDigest.getInstance("SHA-1").digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray())
        val accept = Base64.getEncoder().encodeToString(sum)
        out.write(
            ("HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n" +
                "sec-websocket-accept: $accept\r\n\r\n").toByteArray(),
        )
        out.flush()
        input.read()
        val mask = ByteArray(4)
        val size = input.read() and 0x7F
        input.readNBytes(mask, 0, 4)
        val text = input.readNBytes(size).mapIndexed { i, b -> (b.toInt() xor mask[i % 4].toInt()).toByte() }
        out.write(byteArrayOf(0x81.toByte(), size.toByte()) + text.toByteArray())
        out.write(byteArrayOf(0x88.toByte(), 2, (4001 shr 8).toByte(), 4001.toByte()))
        out.flush()
        input.read()
    }

    private fun line(input: InputStream): String {
        val bytes = generateSequence { input.read().takeIf { it >= 0 } }.takeWhile { it != 10 }
        return bytes.filter { it != 13 }.map { it.toChar() }.joinToString("")
    }

    override fun close() = server.close()

    companion object {
        const val BIG = 6 shl 20
        private const val SHELL = """{"environment":{"environment_id":"env_fake","name":"Fake","hostname":"h",
            "os":"linux","arch":"x86_64","always_on":false,"protocol_version":2,"daemon_version":"0",
            "idle_rss_kb":1,"routes":[]},"projects":[],"active_threads":[],"settled_count":0,"cursor_seq":0}"""
    }
}
