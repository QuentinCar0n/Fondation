package app.fondation.android.ui.message.media

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import androidx.core.content.FileProvider
import java.io.File
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.mimeForFileName

/** A copy under its own name, in the folder the app may share. Those of the last days are removed. */
suspend fun sharedFile(context: Context, name: String, write: (File) -> Unit): File = withContext(Dispatchers.IO) {
    val root = File(context.cacheDir, "shared")
    val old = System.currentTimeMillis() - 2L * 24 * 3_600_000
    root.listFiles()?.filter { it.lastModified() < old }?.forEach { it.deleteRecursively() }
    val folder = File(root, UUID.randomUUID().toString()).apply { mkdirs() }
    File(folder, name.replace('/', '_').ifBlank { "media" }).also(write)
}

fun uriOf(context: Context, file: File): Uri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)

/** The share sheet of the system for files already in the shared folder. */
fun shareFiles(context: Context, files: List<File>) {
    if (files.isEmpty()) return
    val uris = ArrayList(files.map { uriOf(context, it) })
    val type = files.map { mimeForFileName(it.name) }.distinct().singleOrNull() ?: "*/*"
    val send = if (uris.size == 1) Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris[0]) else Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
    send.setType(type).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION).clipData = ClipData.newRawUri(null, uris[0])
    context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION))
}

/** Opens the file with an app of the phone (Quick Look on the iPhone). False: none can. */
fun viewFile(context: Context, file: File, mime: String): Boolean {
    val view = Intent(Intent.ACTION_VIEW).setDataAndType(uriOf(context, file), mime.ifBlank { mimeForFileName(file.name) })
        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
    return try { context.startActivity(view); true } catch (_: ActivityNotFoundException) { false }
}

/** Adds a picture or a video to the gallery. No permission is needed for the app's own files. */
suspend fun saveToGallery(context: Context, file: File, name: String, video: Boolean): Boolean = withContext(Dispatchers.IO) {
    val collection = if (video) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY) else MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    insert(context, collection, file, name, (if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES) + "/Fondation", mimeForFileName(name).takeIf { it.startsWith(if (video) "video/" else "image/") } ?: if (video) "video/mp4" else "image/png")
}

/** Puts a file in Downloads. A name already taken gets " (1)" from the system. */
suspend fun saveToDownloads(context: Context, file: File, name: String): Boolean = withContext(Dispatchers.IO) {
    insert(context, MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), file, name.replace('/', '_'), Environment.DIRECTORY_DOWNLOADS, mimeForFileName(name))
}

private fun insert(context: Context, collection: Uri, file: File, name: String, folder: String, mime: String): Boolean {
    val resolver = context.contentResolver
    val values = ContentValues().apply {
        put(MediaStore.MediaColumns.DISPLAY_NAME, name)
        put(MediaStore.MediaColumns.MIME_TYPE, mime)
        put(MediaStore.MediaColumns.RELATIVE_PATH, folder)
        put(MediaStore.MediaColumns.IS_PENDING, 1)
    }
    val uri = runCatching { resolver.insert(collection, values) }.getOrNull() ?: return false
    return runCatching {
        resolver.openOutputStream(uri)!!.use { out -> file.inputStream().use { it.copyTo(out) } }
        resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
    }.onFailure { resolver.delete(uri, null, null) }.isSuccess
}

/** Copies a picture: other apps paste it as an image. */
suspend fun copyPicture(context: Context, picture: Bitmap, name: String): Boolean = runCatching {
    val file = sharedFile(context, name) { f -> f.outputStream().use { picture.compress(Bitmap.CompressFormat.PNG, 100, it) } }
    context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newUri(context.contentResolver, name, uriOf(context, file)))
}.isSuccess
