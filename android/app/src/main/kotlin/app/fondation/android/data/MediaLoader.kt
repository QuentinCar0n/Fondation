package app.fondation.android.data

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.util.Base64
import android.util.LruCache
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.unit.IntSize
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.BytesResponse
import uniffi.fondation_client_core.ClientException
import uniffi.fondation_client_core.MarkdownMediaError
import uniffi.fondation_client_core.MarkdownMediaFailure
import uniffi.fondation_client_core.MarkdownMediaRequest
import uniffi.fondation_client_core.MarkdownMediaSource
import uniffi.fondation_client_core.QueryItem
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.Transfer
import uniffi.fondation_client_core.TransferObserver
import uniffi.fondation_client_core.TransferPhase
import uniffi.fondation_client_core.markdownMediaError
import uniffi.fondation_client_core.markdownMediaImageRequest
import uniffi.fondation_client_core.markdownMediaMetaRequest

/** Why a picture or a file does not show, in words of the core. */
class MediaException(val error: MarkdownMediaError) : Exception(error.message)

class Picture(val image: ImageBitmap, val size: IntSize)

data class MediaMeta(val name: String, val width: Int, val height: Int, val bytes: Long, val version: String?)

/**
 * The pictures and files of the messages. Those of the machine come through the daemon, at the
 * width asked; those of the web as they are. One download serves every view that waits for it.
 * Decoded pictures are kept up to 96 MB, files up to 256 MB.
 */
class MediaLoader(private val repo: FondationRepository, private val folder: File, private val now: () -> Long = System::currentTimeMillis) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val running = ConcurrentHashMap<String, Deferred<Any?>>()
    private val slots = Semaphore(4)
    private val sizes = ConcurrentHashMap<String, IntSize>()
    private val metas = ConcurrentHashMap<String, Pair<Long, MediaMeta>>()
    private val progress = ConcurrentHashMap<String, MutableStateFlow<Float?>>()
    private val pictures = object : LruCache<String, Picture>(PICTURES_KB) {
        override fun sizeOf(key: String, value: Picture) = value.image.width * value.image.height * 4 / 1024
    }

    private fun MarkdownMediaSource.address(threadId: String?): String = when (this) {
        is MarkdownMediaSource.Web -> url
        is MarkdownMediaSource.Local -> "file:$path"
        is MarkdownMediaSource.Host -> "${repo.currentMachine()}|${if (path.startsWith("/")) "" else threadId}|$path"
    }

    fun cached(source: MarkdownMediaSource, threadId: String?, width: Int?): Picture? = pictures.get("${source.address(threadId)}@$width")
    fun knownSize(source: MarkdownMediaSource, threadId: String?): IntSize? = sizes[source.address(threadId)]
    /** Part of the picture already here, while it downloads. */
    fun progress(source: MarkdownMediaSource, threadId: String?): StateFlow<Float?> =
        progress.computeIfAbsent(source.address(threadId)) { MutableStateFlow(null) }

    /** Size and version of a picture of the machine; null for one of the web, which has none before it is here. */
    suspend fun meta(source: MarkdownMediaSource, threadId: String?): MediaMeta? {
        if (source !is MarkdownMediaSource.Host) return null
        val key = source.address(threadId)
        metas[key]?.takeIf { now() - it.first < META_MS }?.let { return it.second }
        return once("meta:$key") {
            val answer = ask(markdownMediaMetaRequest(source.path, threadId))
            val body = parseObject(answer.data?.decodeToString()) ?: throw failure(MarkdownMediaFailure.Undecodable)
            MediaMeta(
                body.string("name").orEmpty(), body.long("width")?.toInt() ?: 0, body.long("height")?.toInt() ?: 0, body.long("bytes") ?: 0, body.string("version"),
            ).also { m -> metas[key] = now() to m; if (m.width > 0 && m.height > 0) sizes[key] = IntSize(m.width, m.height) }
        }
    }

    /** [width] null: the original. */
    suspend fun picture(source: MarkdownMediaSource, threadId: String?, width: Int?): Picture {
        val address = source.address(threadId)
        val key = "$address@$width"
        pictures.get(key)?.let { return it }
        return once(key) {
            val meta = meta(source, threadId)
            val file = original(source, threadId, width, meta)
            val picture = decode(file, width) ?: run { file.delete(); throw failure(MarkdownMediaFailure.Undecodable) }
            if (meta == null) sizes[address] = picture.size
            pictures.put(key, picture)
            picture
        }
    }

    /** "Retry": nothing kept of it is used again. */
    fun forget(source: MarkdownMediaSource, threadId: String?) {
        val key = source.address(threadId)
        metas.remove(key)
        sizes.remove(key)
    }

    /** The bytes in a file of the cache. */
    suspend fun original(source: MarkdownMediaSource, threadId: String?, width: Int? = null, meta: MediaMeta? = null): File = when (source) {
        is MarkdownMediaSource.Local -> File(source.path).takeIf { it.canRead() } ?: throw failure(MarkdownMediaFailure.LocalFile)
        is MarkdownMediaSource.Web -> kept("web:${source.url}") { fetch(source.url, it) }
        is MarkdownMediaSource.Host -> {
            val m = meta ?: meta(source, threadId)
            kept("host:${source.address(threadId)}@$width@${m?.version}", store = m?.version != null) { target ->
                val flow = progress.computeIfAbsent(source.address(threadId)) { MutableStateFlow(null) }
                val transfer = Transfer(object : TransferObserver {
                    override fun onProgress(phase: TransferPhase, done: ULong, total: ULong?) {
                        if (phase == TransferPhase.RECEIVING && total != null && total > 0uL) flow.value = (done.toDouble() / total.toDouble()).toFloat()
                    }
                })
                try {
                    write(ask(markdownMediaImageRequest(source.path, threadId, width?.toUInt(), m?.version), transfer), target)
                } finally {
                    flow.value = null
                }
            }
        }
    }

    /** An attachment of a message. Its name is its content: it never changes. */
    suspend fun asset(hash: String): File = kept("asset:$hash") { target -> write(bytes("/api/assets/$hash", emptyList(), null), target) }

    /** A file of a project, as it is now: videos and sounds, which the route of the pictures does not give. */
    suspend fun projectFile(projectId: String, path: String): File = kept("file:${repo.currentMachine()}|$projectId|$path", store = false) { target ->
        write(bytes("/api/projects/$projectId/file/raw", listOf(QueryItem("path", path)), null), target)
    }

    suspend fun assetPicture(hash: String, width: Int): Picture {
        val key = "asset:$hash@$width"
        pictures.get(key)?.let { return it }
        return once(key) { (decode(asset(hash), width) ?: throw failure(MarkdownMediaFailure.Undecodable)).also { pictures.put(key, it) } }
    }

    /** "Open on computer": the file opens on the machine. */
    suspend fun openOnHost(path: String, threadId: String?): Boolean {
        val body = kotlinx.serialization.json.buildJsonObject {
            put("path", kotlinx.serialization.json.JsonPrimitive(path)); put("thread", kotlinx.serialization.json.JsonPrimitive(threadId))
        }
        return CoreDaemonApi(repo).post("/api/media/open", body.toString()).getOrNull()?.ok == true
    }

    private suspend fun ask(request: MarkdownMediaRequest, transfer: Transfer? = null) =
        bytes(request.path, request.query.map { QueryItem(it.name, it.value) }, transfer)

    private suspend fun bytes(path: String, query: List<QueryItem>, transfer: Transfer?): BytesResponse {
        folder.mkdirs()
        val answer = repo.call { requestBytes(RequestMethod.GET, path, query, null, BytesOptions(idleTimeoutMs = 25_000u, anyStatus = true, folder = folder.absolutePath), transfer) }
            .getOrElse { e ->
                throw failure(if ((e.cause as? ClientException) is ClientException.InvalidState) MarkdownMediaFailure.NoHost else MarkdownMediaFailure.Offline)
            }
        if (answer.status.toInt() !in 200..299) throw failure(MarkdownMediaFailure.Status(answer.status, answer.data?.decodeToString().orEmpty()))
        return answer
    }

    private fun write(answer: BytesResponse, target: File) {
        val path = answer.filePath
        if (path != null) File(path).let { if (!it.renameTo(target)) { it.copyTo(target, true); it.delete() } } else target.writeBytes(answer.data ?: ByteArray(0))
    }

    private fun fetch(url: String, target: File) {
        if (url.startsWith("data:")) {
            val comma = url.indexOf(',').takeIf { it > 0 } ?: throw failure(MarkdownMediaFailure.Undecodable)
            val body = url.substring(comma + 1)
            val data = runCatching { if (url.substring(0, comma).endsWith(";base64")) Base64.decode(body, Base64.DEFAULT) else android.net.Uri.decode(body).encodeToByteArray() }
            target.writeBytes(data.getOrElse { throw failure(MarkdownMediaFailure.Undecodable) })
            return
        }
        val connection = try { URL(url).openConnection() as HttpURLConnection } catch (_: Exception) { throw failure(MarkdownMediaFailure.Offline) }
        try {
            connection.connectTimeout = 25_000
            connection.readTimeout = 25_000
            connection.setRequestProperty("User-Agent", "Mozilla/5.0 (Android)")
            val status = connection.responseCode
            if (status !in 200..299) throw failure(MarkdownMediaFailure.Status(status.toUShort(), ""))
            connection.inputStream.use { input -> target.outputStream().use { input.copyTo(it) } }
        } catch (_: SocketTimeoutException) {
            throw failure(MarkdownMediaFailure.TimedOut)
        } catch (_: IOException) {
            throw failure(MarkdownMediaFailure.Offline)
        } finally {
            connection.disconnect()
        }
    }

    /** A file of the cache under the name of its address. [store] false: read again each time. */
    private suspend fun kept(key: String, store: Boolean = true, load: suspend (File) -> Unit): File = withContext(Dispatchers.IO) {
        val file = File(folder, sha(key))
        if (store && file.exists()) { file.setLastModified(now()); return@withContext file }
        once("disk:$key") {
            slots.withPermit {
                folder.mkdirs()
                val part = File.createTempFile("part", null, folder)
                try { load(part); if (!part.renameTo(file)) throw failure(MarkdownMediaFailure.Offline) } finally { part.delete() }
                trim()
                file
            }
        }
    }

    private fun trim() {
        val files = folder.listFiles()?.sortedBy { it.lastModified() } ?: return
        var total = files.sumOf { it.length() }
        for (f in files) { if (total <= FILES_BYTES) return; total -= f.length(); f.delete() }
    }

    private fun decode(file: File, width: Int?): Picture? = runCatching {
        var full = IntSize.Zero
        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(file.readBytes()))) { decoder, info, _ ->
            full = IntSize(info.size.width, info.size.height)
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            // A picture larger than the screen of any phone would not fit in a texture.
            val limit = width ?: MAX_SIDE
            val side = if (width != null) info.size.width else maxOf(info.size.width, info.size.height)
            if (side > limit) decoder.setTargetSize((info.size.width.toLong() * limit / side).toInt().coerceAtLeast(1), (info.size.height.toLong() * limit / side).toInt().coerceAtLeast(1))
        }
        val drawn = bitmap.copy(Bitmap.Config.HARDWARE, false) ?: bitmap
        Picture(drawn.asImageBitmap(), full)
    }.getOrNull()

    /** One run for all who ask the same thing at the same time. It goes on when one of them leaves. */
    private suspend fun <T> once(key: String, block: suspend () -> T): T {
        val started = CompletableDeferred<Unit>()
        val job = running.computeIfAbsent(key) { scope.async { started.await(); try { block() } finally { running.remove(key) } } }
        started.complete(Unit)
        @Suppress("UNCHECKED_CAST")
        return (job.await() as T)
    }

    private fun failure(why: MarkdownMediaFailure) = MediaException(markdownMediaError(why))

    private fun sha(text: String) = MessageDigest.getInstance("SHA-256").digest(text.encodeToByteArray()).joinToString("") { "%02x".format(it) }

    private companion object {
        const val PICTURES_KB = 96 * 1024
        const val FILES_BYTES = 256L * 1024 * 1024
        const val META_MS = 300_000L
        const val MAX_SIDE = 4096
    }
}
