package app.fondation.android.ui.approvals

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.fondation.android.R
import app.fondation.android.ui.attachments.AssetUploads
import app.fondation.android.ui.attachments.LocalFile
import app.fondation.android.ui.attachments.ReadFiles
import app.fondation.android.ui.thread.UiText
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.QuestionAttachments
import uniffi.fondation_client_core.TurnAttachment

/** Why files did not join an answer. */
data class FilesFailure(val title: UiText, val reasons: List<UiText>)

/**
 * The files joined to the answers of a thread, by request, until they are sent. The limit and the
 * bookkeeping are those of the core; this adds what the screen follows.
 */
class QuestionFiles(private val uploads: AssetUploads, private val scope: CoroutineScope) {
    private val drafts = QuestionAttachments()
    private var version by mutableIntStateOf(0)
    var failure by mutableStateOf<FilesFailure?>(null)
        private set

    fun of(requestId: String): List<TurnAttachment> { version; return drafts.attachments(requestId) }
    fun uploading(requestId: String): Boolean { version; return drafts.isUploading(requestId) }
    fun remove(requestId: String, hash: String) { drafts.remove(requestId, hash); version++ }
    fun take(requestId: String): List<TurnAttachment> = drafts.take(requestId).also { version++ }
    /** A refused answer gives its files back. */
    fun giveBack(requestId: String, files: List<TurnAttachment>) { drafts.append(requestId, files); version++ }
    fun dismissFailure() { failure = null }

    /** [read] runs while Submit waits. [pasted]: the alert speaks of an image, and lists every problem. */
    fun add(requestId: String, pasted: Boolean = false, read: suspend () -> ReadFiles) {
        drafts.beginUpload(requestId)
        version++
        scope.launch {
            try {
                val got = read()
                val problems: List<UiText> = got.warnings.map { UiText.Raw(it) } + send(requestId, got.files)
                if (problems.isNotEmpty()) failure = FilesFailure(
                    UiText.of(if (pasted) R.string.could_not_paste_image else R.string.could_not_attach_file), problems,
                )
            } finally {
                drafts.endUpload(requestId)
                version++
            }
        }
    }

    private suspend fun send(requestId: String, files: List<LocalFile>): List<UiText> {
        val room = (MAX - drafts.attachments(requestId).size).coerceAtLeast(0)
        var refused = files.size - files.take(room).size
        var failed = false
        // A file already joined is the same one: its name is its content.
        for (f in files.take(room)) when (val ref = uploads.upload(f) {}) {
            null -> failed = true
            else -> if (drafts.attachments(requestId).none { it.hashBlake3 == ref.hashBlake3 }) refused += drafts.append(requestId, listOf(ref)).toInt()
        }
        version++
        return listOfNotNull(UiText.of(R.string.upload_failed).takeIf { failed }, UiText.of(R.string.too_many_attachments).takeIf { refused > 0 })
    }

    private companion object { val MAX = uniffi.fondation_client_core.attachmentLimits().maxCount.toInt() }
}
