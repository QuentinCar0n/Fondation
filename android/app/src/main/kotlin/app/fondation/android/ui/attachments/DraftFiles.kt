package app.fondation.android.ui.attachments

import androidx.compose.ui.graphics.ImageBitmap
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.IncomingFile
import uniffi.fondation_client_core.IntakeWarning
import uniffi.fondation_client_core.TurnAttachment
import uniffi.fondation_client_core.attachmentLimits
import uniffi.fondation_client_core.checkAttachments
import uniffi.fondation_client_core.checkSharedFiles
import uniffi.fondation_client_core.intakeWarningText

/** Where a file of the draft stands. */
sealed interface FilePhase {
    /** [part] only grows, and stops at 1. Under 0.02 nothing is known yet: the ring turns. */
    data class Uploading(val part: Float = 0f) : FilePhase
    data object Failed : FilePhase
    /** [fresh]: it just arrived, a green check shows for a moment. */
    data class Ready(val ref: TurnAttachment, val fresh: Boolean = false) : FilePhase
}

/** A file of the draft. The same chip from the pick to the send: only its [phase] changes. */
data class DraftFile(val key: String, val name: String, val mime: String, val bytes: Long, val phase: FilePhase, val local: File? = null) {
    val ref: TurnAttachment? get() = (phase as? FilePhase.Ready)?.ref
    val isImage: Boolean get() = mime.startsWith("image/")
}

data class DraftFilesState(
    val files: List<DraftFile> = emptyList(),
    /** Pasted images being read. */
    val preparing: Int = 0,
    /** Why something was left out. It goes by itself after a while. */
    val notice: String? = null,
) {
    val ready: List<TurnAttachment> get() = files.mapNotNull { it.ref }
    val uploading: Boolean get() = files.any { it.phase is FilePhase.Uploading }
    /** How many more the message can take. */
    val room: Int get() = (MAX - files.size).coerceAtLeast(0)

    companion object { val MAX by lazy { attachmentLimits().maxCount.toInt() } }
}

/**
 * The files of one draft. Everything comes in by [take]: the tray, the camera, a drop, a paste and
 * a share follow the same limits. Each accepted file goes to the machine at once.
 */
class DraftFiles(
    private val uploads: AssetUploads, private val scope: CoroutineScope, private val resize: () -> Boolean = { true },
    private val normalize: suspend (List<LocalFile>, Boolean) -> List<LocalFile> = { files, _ -> files },
) {
    private val _state = MutableStateFlow(DraftFilesState())
    val state: StateFlow<DraftFilesState> = _state.asStateFlow()
    private var noticeTimer: Job? = null
    private val new = ConcurrentHashMap.newKeySet<String>()
    /** True once, for the entry of a chip the user just added. */
    fun isNew(key: String): Boolean = new.remove(key)
    /** Small pictures of the chips, by key. */
    val thumbs = ConcurrentHashMap<String, ImageBitmap>()

    /** Reads, converts, checks, sends. [pastes]: how many places wait for a picture meanwhile. */
    fun take(pastes: Int = 0, read: suspend () -> ReadFiles): Job = scope.launch {
        _state.update { it.copy(preparing = it.preparing + pastes) }
        val got = try { read() } finally { _state.update { it.copy(preparing = (it.preparing - pastes).coerceAtLeast(0)) } }
        val (sendable, odd) = normalize(got.files, resize()).partition { !it.isImage || it.mime in Uploadable }
        val warnings = got.warnings + odd.map { intakeWarningText(IntakeWarning.UNSUPPORTED_UPLOAD_IMAGE_TYPE, it.name) }
        val now = _state.value
        val verdict = checkAttachments(
            sendable.map { IncomingFile(it.name, it.mime, it.bytes.toULong()) }, now.files.size.toUInt(), now.files.filter { it.isImage }.sumOf { it.bytes }.toULong(),
        )
        val accepted = verdict.accepted.map { sendable[it.toInt()] }
        (odd + (sendable - accepted.toSet())).forEach { it.file.delete() }
        show((warnings + listOfNotNull(verdict.message)).joinToString("\n").ifEmpty { null })
        accepted.forEach(::add)
    }

    /**
     * What another app shared. Its rules are stricter than those of a pick, and a draft that is
     * full says how many files it left out.
     */
    fun takeShared(serverTakesFiles: Boolean, read: suspend () -> ReadFiles): Job = scope.launch {
        val got = read()
        val verdict = checkSharedFiles(got.files.map { IncomingFile(it.name, it.mime, it.bytes.toULong()) }, serverTakesFiles)
        val taken = normalize(verdict.accepted.map { got.files[it.toInt()] }, resize())
        val fit = taken.take(_state.value.room)
        val over = taken.size - fit.size
        val lines = got.warnings + listOfNotNull(
            verdict.message,
            when (over) { 0 -> null; 1 -> "1 shared file was skipped because this draft reached the attachment limit."; else -> "$over shared files were skipped because this draft reached the attachment limit." },
        )
        show(lines.joinToString("\n").ifEmpty { null })
        fit.forEach(::add)
    }

    fun add(file: LocalFile) {
        val item = DraftFile(UUID.randomUUID().toString(), file.name, file.mime, file.bytes, FilePhase.Uploading(), file.file)
        new += item.key
        _state.update { it.copy(files = it.files + item) }
        upload(item.key, file)
    }

    /** Files that are on the machine already: a message taken back, a draft of before. */
    fun restore(refs: List<TurnAttachment>) = _state.update { s ->
        val known = s.ready.map { it.hashBlake3 }.toSet()
        s.copy(files = refs.filter { it.hashBlake3 !in known }.distinctBy { it.hashBlake3 }.map { DraftFile("asset:${it.hashBlake3}", it.filename, it.mime, it.sizeBytes.toLong(), FilePhase.Ready(it)) } + s.files)
    }

    fun retry(key: String) {
        val item = _state.value.files.firstOrNull { it.key == key && it.phase is FilePhase.Failed } ?: return
        val file = item.local?.takeIf { it.exists() } ?: return
        change(key) { it.copy(phase = FilePhase.Uploading()) }
        upload(key, LocalFile(item.name, item.mime, file))
    }

    /** Only the draft forgets it: what reached the machine stays there. */
    fun remove(key: String) {
        _state.value.files.firstOrNull { it.key == key }?.local?.delete()
        _state.update { s -> s.copy(files = s.files.filter { it.key != key }) }
        thumbs.remove(key)
    }

    /** The files that leave with a message. The ones still on their way stay in the draft. */
    fun sent(refs: List<TurnAttachment>) {
        _state.update { s -> s.copy(files = s.files.filter { it.ref == null || it.ref !in refs }) }
        thumbs.keys.retainAll(_state.value.files.map { it.key }.toSet())
    }

    fun show(notice: String?) {
        if (notice == null) return
        noticeTimer?.cancel()
        _state.update { it.copy(notice = notice) }
        noticeTimer = scope.launch { delay(6_000); dismissNotice() }
    }

    fun dismissNotice() = _state.update { it.copy(notice = null) }

    private fun upload(key: String, file: LocalFile) = scope.launch {
        val ref = uploads.upload(file) { part -> change(key) { f -> (f.phase as? FilePhase.Uploading)?.let { f.copy(phase = FilePhase.Uploading(part.coerceIn(it.part, 1f))) } ?: f } }
        if (ref == null) { change(key) { it.copy(phase = FilePhase.Failed) }; return@launch }
        // Taken out of the draft meanwhile: it does not come back.
        change(key) { it.copy(phase = FilePhase.Ready(ref, fresh = true)) }
        delay(1_300)
        change(key) { f -> (f.phase as? FilePhase.Ready)?.let { f.copy(phase = it.copy(fresh = false)) } ?: f }
    }

    private fun change(key: String, by: (DraftFile) -> DraftFile) = _state.update { s -> s.copy(files = s.files.map { if (it.key == key) by(it) else it }) }

    private companion object { val Uploadable = setOf("image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml") }
}
