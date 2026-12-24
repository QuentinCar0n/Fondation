package app.fondation.android.ui.message.media

import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import app.fondation.android.R
import app.fondation.android.data.MediaException
import app.fondation.android.ui.components.LocalToasts
import app.fondation.android.ui.components.ToastCenter
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

enum class MediaJob { Save, Share }

/** Saves and shares under way, by address: one at a time per media, seen by every view of it. */
object MediaJobs {
    val running = mutableStateMapOf<String, MediaJob>()
    val saved = mutableStateMapOf<String, Boolean>()
    /** Not the scope of a composable: the menu that starts a job closes at once, and would end it. */
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
}

/** "Save image", "Save video" and "Share", with their messages. [load] gives the file. */
class MediaActions(private val context: Context, private val toasts: ToastCenter) {
    fun save(key: String, name: String, video: Boolean, load: suspend () -> File) = run(key, MediaJob.Save) {
        val failure = context.getString(if (video) R.string.save_video_failed else R.string.save_image_failed)
        val file = try { load() } catch (e: MediaException) { toasts.failure(failure, e.error.message); return@run }
        if (saveToGallery(context, file, name, video)) { MediaJobs.saved[key] = true; toasts.success(context.getString(R.string.saved_to_photos)) }
        else toasts.failure(failure, context.getString(R.string.try_again_sentence))
    }

    fun share(key: String, name: String, load: suspend () -> File) = run(key, MediaJob.Share) {
        val file = try { load() } catch (e: MediaException) { toasts.failure(context.getString(R.string.share_file_failed), e.error.message); return@run }
        shareFiles(context, listOf(sharedFile(context, name) { file.copyTo(it, true) }))
    }

    private fun run(key: String, job: MediaJob, block: suspend () -> Unit) {
        if (MediaJobs.running[key] != null) return
        MediaJobs.running[key] = job
        MediaJobs.scope.launch { try { block() } finally { MediaJobs.running.remove(key) } }
    }
}

@Composable
fun rememberMediaActions(): MediaActions {
    val context = LocalContext.current
    val toasts = LocalToasts.current
    return remember(context, toasts) { MediaActions(context, toasts) }
}
