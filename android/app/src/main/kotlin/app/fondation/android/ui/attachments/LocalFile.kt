package app.fondation.android.ui.attachments

import android.content.ContentResolver
import android.content.Context
import android.database.Cursor
import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.io.InputStream
import java.util.UUID
import kotlin.math.max
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.IntakeWarning
import uniffi.fondation_client_core.attachmentLimits
import uniffi.fondation_client_core.intakeWarningText
import uniffi.fondation_client_core.mimeForFileName

/** A file of the draft, copied in the cache of the app: a picker or another app may take its own back. */
data class LocalFile(val name: String, val mime: String, val file: File) {
    val bytes: Long get() = file.length()
    val isImage: Boolean get() = mime.startsWith("image/")
}

/** What was read, and one line for each file that was not. */
data class ReadFiles(val files: List<LocalFile>, val warnings: List<String> = emptyList()) {
    operator fun plus(other: ReadFiles) = ReadFiles(files + other.files, warnings + other.warnings)
}

/** Images no provider needs converted. */
private val Sendable = setOf("image/png", "image/jpeg", "image/gif", "image/webp")
/** The drawings of these are kept as they are. */
private val Untouched = setOf("image/gif", "image/svg+xml")

/**
 * Reads what the user picks, takes, drops, pastes or shares, one file at a time and as a stream: a
 * file over the limit is refused without filling the memory or the disk.
 */
class FileIntake(context: Context) {
    private val resolver: ContentResolver = context.contentResolver
    private val folder = File(context.cacheDir, "drafts")
    private val limits by lazy { attachmentLimits() }

    fun newFile(): File { folder.mkdirs(); return File(folder, UUID.randomUUID().toString()) }

    /** Copies of drafts that are gone. A draft kept longer than a day is on the machine already. */
    suspend fun trim() = withContext(Dispatchers.IO) {
        val limit = System.currentTimeMillis() - 24 * 3_600_000L
        folder.listFiles()?.forEach { if (it.lastModified() < limit) it.delete() }
    }

    /** Photos of the system picker: named by their place, images and videos only. */
    suspend fun photos(uris: List<Uri>, name: (Int) -> String = { "Photo${it + 1}" }): ReadFiles = each(uris) { i, uri ->
        val label = name(i)
        val mime = resolver.getType(uri) ?: "image/jpeg"
        if (!mime.startsWith("image/") && !mime.startsWith("video/")) return@each warn(IntakeWarning.UNSUPPORTED_FILE_TYPE, label)
        val ext = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime) ?: "jpg"
        copy(uri, "$label.$ext", mime, IntakeWarning.FAILED_TO_READ, label)
    }

    /** Files of the document picker, or shared by another app. */
    suspend fun documents(uris: List<Uri>): ReadFiles = each(uris) { i, uri -> document(uri, i) }

    private fun document(uri: Uri, index: Int): ReadFiles {
        val given = resolver.getType(uri)
        val shown = displayName(uri)
        val name = shown ?: fallbackName(given, index)
        if (given == DocumentsContract.Document.MIME_TYPE_DIR) return warn(IntakeWarning.UNREADABLE, name)
        // The system often knows the type better than the name does.
        val mime = given?.takeIf { it != "application/octet-stream" } ?: mimeForFileName(name)
        return copy(uri, name, mime, IntakeWarning.UNREADABLE, name)
    }

    private fun fallbackName(mime: String?, index: Int): String {
        val ext = mime?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) } ?: "dat"
        return if (mime?.startsWith("image/") == true) "Image${index + 1}.$ext" else "File${index + 1}.$ext"
    }

    /** A picture the camera wrote in [file]. */
    suspend fun camera(file: File): ReadFiles = withContext(Dispatchers.IO) {
        if (file.length() == 0L) warn(IntakeWarning.FAILED_TO_READ, "Photo.jpg") else ReadFiles(listOf(LocalFile("Photo.jpg", "image/jpeg", file)))
    }

    suspend fun text(name: String, text: String): LocalFile = withContext(Dispatchers.IO) { LocalFile(name, "text/plain", newFile().apply { writeText(text) }) }

    private suspend fun each(uris: List<Uri>, read: (Int, Uri) -> ReadFiles): ReadFiles = withContext(Dispatchers.IO) {
        uris.foldIndexed(ReadFiles(emptyList())) { i, all, uri -> all + read(i, uri) }
    }

    private fun warn(why: IntakeWarning, name: String) = ReadFiles(emptyList(), listOf(intakeWarningText(why, name)))

    private fun copy(uri: Uri, name: String, mime: String, failed: IntakeWarning, label: String): ReadFiles {
        val image = mime.startsWith("image/")
        // An image over the limit may come under it once converted or reduced.
        val cap = limits.maxFileBytes.toLong() * if (image) 4 else 1
        val tooLarge = if (image) IntakeWarning.IMAGE_TOO_LARGE else IntakeWarning.FILE_TOO_LARGE
        if ((size(uri) ?: 0) > cap) return warn(tooLarge, name)
        val target = newFile()
        val read = runCatching { resolver.openInputStream(uri)?.use { copyUpTo(it, target, cap) } }.getOrNull()
        return when {
            read == null -> { target.delete(); warn(failed, label) }
            read > cap -> { target.delete(); warn(tooLarge, name) }
            read == 0L -> { target.delete(); warn(IntakeWarning.EMPTY_OR_UNREADABLE, name) }
            else -> ReadFiles(listOf(LocalFile(name, mime, target)))
        }
    }

    private fun size(uri: Uri): Long? = query(uri, OpenableColumns.SIZE) { if (it.isNull(0)) null else it.getLong(0) }
    fun displayName(uri: Uri): String? =
        query(uri, OpenableColumns.DISPLAY_NAME) { it.getString(0) }?.ifBlank { null } ?: uri.lastPathSegment?.substringAfterLast('/')?.takeIf { uri.scheme == "file" }

    private fun <T> query(uri: Uri, column: String, read: (Cursor) -> T?): T? =
        runCatching { resolver.query(uri, arrayOf(column), null, null, null)?.use { if (it.moveToFirst()) read(it) else null } }.getOrNull()

    /** HEIC and the other formats no provider reads become JPEG; [resize]: 2000 px at most on the long side. */
    suspend fun normalize(files: List<LocalFile>, resize: Boolean): List<LocalFile> = withContext(Dispatchers.Default) { files.map { normalize(it, resize) } }

    private fun normalize(f: LocalFile, resize: Boolean): LocalFile {
        if (!f.isImage || f.mime in Untouched) return f
        val convert = f.mime !in Sendable
        val limit = limits.resizeLongestEdge.toInt()
        var reduced = false
        val bitmap = runCatching {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(f.file)) { decoder, info, _ ->
                val longest = max(info.size.width, info.size.height)
                reduced = resize && longest > limit
                // Nothing to change: only the header is worth reading.
                if (!reduced && !convert) decoder.setTargetSampleSize(8)
                else if (reduced) {
                    val factor = limit.toDouble() / longest
                    decoder.setTargetSize(max(1, (info.size.width * factor).roundToInt()), max(1, (info.size.height * factor).roundToInt()))
                }
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                decoder.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
            }
        }.getOrNull() ?: return f
        if (!reduced && !convert) { bitmap.recycle(); return f }
        val png = f.mime == "image/png"
        val out = newFile()
        val base = f.name.substringBeforeLast('.', f.name)
        val drawn = if (png || !bitmap.hasAlpha()) bitmap else opaque(bitmap)
        val written = runCatching { out.outputStream().use { drawn.compress(if (png) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, 86, it) } }.getOrDefault(false)
        bitmap.recycle()
        if (!written) { out.delete(); return f }
        f.file.delete()
        return if (png) LocalFile("$base.png", "image/png", out) else LocalFile("$base.jpg", "image/jpeg", out)
    }

    /** A JPEG has no transparency: white behind, not the black of the encoder. */
    private fun opaque(source: Bitmap): Bitmap {
        val out = Bitmap.createBitmap(source.width, source.height, Bitmap.Config.ARGB_8888)
        android.graphics.Canvas(out).apply { drawColor(android.graphics.Color.WHITE); drawBitmap(source, 0f, 0f, null) }
        return out
    }
}

/** The bytes copied, or more than [cap] as soon as they pass it. */
internal fun copyUpTo(input: InputStream, target: File, cap: Long): Long {
    var total = 0L
    target.outputStream().use { out ->
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            total += n
            if (total > cap) break
            out.write(buffer, 0, n)
        }
    }
    return total
}
