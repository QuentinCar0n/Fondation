package app.fondation.android.ui.composer

import android.content.Context
import app.fondation.android.data.FondationRepository
import app.fondation.android.data.SettingsStore
import app.fondation.android.ui.attachments.AssetUploads
import app.fondation.android.ui.attachments.ContextDraft
import app.fondation.android.ui.attachments.CoreAssetUploads
import app.fondation.android.ui.attachments.DraftFiles
import app.fondation.android.ui.attachments.FileIntake
import app.fondation.android.ui.attachments.LocalFile
import app.fondation.android.ui.attachments.hasAsset
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.PasteOutcome
import uniffi.fondation_client_core.ThreadDraft
import uniffi.fondation_client_core.TurnAttachment
import uniffi.fondation_client_core.newThreadDraftId
import uniffi.fondation_client_core.pasteOutcome
import uniffi.fondation_client_core.pastedTextName
import uniffi.fondation_client_core.promptWithLine
import uniffi.fondation_client_core.promptWithWord
import uniffi.fondation_client_core.saveThreadDraft
import uniffi.fondation_client_core.threadDraft

/** Where a message is written: an open thread, or a new chat of a project. */
data class DraftKey(val threadId: String?, val projectId: String? = null) {
    /** Its name on the disk. */
    val id: String get() = threadId ?: projectId?.let { "${newThreadDraftId()}:$it" } ?: newThreadDraftId()
}

/** What another screen asks of the composer of a draft, once it shows. */
enum class ComposerAction { Send, Model, Attach, Dictate, Camera, Files, Paste }

/** What leaves with a message. */
data class DraftContent(val text: String, val files: List<TurnAttachment>, val contexts: List<ComposerContextReference>) {
    val isEmpty: Boolean get() = text.isBlank() && files.isEmpty() && contexts.isEmpty()
}

/**
 * The unsent message of one place: its text, its files, its context. It outlives its screen, and
 * its text and its files survive the end of the app.
 */
class MessageDraft(val key: DraftKey, private val scope: CoroutineScope, val files: DraftFiles, val contexts: ContextDraft, private val store: suspend () -> SettingsStore?, private val textFile: suspend (String, String) -> LocalFile) {
    private val _text = MutableStateFlow("")
    val text: StateFlow<String> = _text.asStateFlow()
    private val _pasteTooLarge = MutableStateFlow(false)
    val pasteTooLarge: StateFlow<Boolean> = _pasteTooLarge.asStateFlow()
    private val _actions = Channel<ComposerAction>(Channel.CONFLATED)
    /** Taken once, by the composer on screen. */
    val actions = _actions.receiveAsFlow()
    /** The model was picked for this draft, not only kept from another one. */
    val picked = MutableStateFlow(false)
    /** The permission mode of the next message, when it was changed here. */
    val mode = MutableStateFlow<String?>(null)

    init { scope.launch { restore() } }

    @OptIn(FlowPreview::class)
    private suspend fun restore() {
        val settings = store() ?: return
        val saved = withContext(Dispatchers.IO) { threadDraft(settings.state, key.id) }
        var kept = saved ?: ThreadDraft("", emptyList())
        if (saved != null) {
            // Typed while the disk answered: both stay.
            _text.value = if (_text.value.isEmpty()) saved.text else promptWithLine(saved.text, _text.value)
            files.restore(saved.attachments)
        }
        combine(_text, files.state) { t, f -> ThreadDraft(t, f.ready) }.debounce(400).collect { d ->
            if (d != kept) withContext(Dispatchers.IO) { settings.save("draft") { saveThreadDraft(settings.state, key.id, d) } }
            kept = d
        }
    }

    fun set(text: String) { _text.value = text }

    /**
     * The text of the field after a change. Links to a context become chips, and a block too long
     * for a message becomes a file.
     */
    fun type(text: String): String {
        val before = _text.value
        if (text == before) return text
        val rest = contexts.paste(before, text)
        when (val outcome = pasteOutcome(before, rest, files.state.value.files.size.toUInt())) {
            PasteOutcome.Inline -> set(rest)
            PasteOutcome.TooLarge -> { _text.value = before; _pasteTooLarge.value = true }
            is PasteOutcome.Attach -> {
                _text.value = before
                scope.launch { files.add(textFile(pastedTextName(files.state.value.files.map { it.name }), outcome.text)) }
            }
        }
        return _text.value
    }

    fun dismissPaste() { _pasteTooLarge.value = false }

    /** A text from elsewhere, on a line of its own after what is there. */
    fun append(text: String) = set(promptWithLine(_text.value, text))
    /** "Skills": the sign that opens their menu, after what is written. */
    fun startSkill() = set(promptWithWord(_text.value, "$"))
    fun ask(action: ComposerAction) { _actions.trySend(action) }

    fun content() = DraftContent(_text.value, files.state.value.ready, contexts.state.value.chips)

    /** [sent] left: what was typed or added meanwhile stays. */
    fun clear(sent: DraftContent) {
        if (_text.value == sent.text) _text.value = ""
        files.sent(sent.files)
        contexts.clear(sent.contexts)
    }

    /** A message comes back: before what was typed since. */
    fun giveBack(text: String, attachments: List<TurnAttachment>) {
        if (text.isNotBlank()) set(if (_text.value.isBlank()) text else promptWithLine(text, _text.value))
        files.restore(attachments)
    }
}

/** The drafts of the app. A text for a screen that is not there yet waits in its draft. */
class DraftStore(private val repo: FondationRepository, private val scope: CoroutineScope, private val settings: suspend () -> SettingsStore, context: Context, uploads: AssetUploads = CoreAssetUploads(repo)) {
    val intake = FileIntake(context)
    private val uploads = uploads
    private val drafts = ConcurrentHashMap<String, MessageDraft>()
    @Volatile private var known: SettingsStore? = null

    init { scope.launch { known = settings(); intake.trim() } }

    fun of(key: DraftKey): MessageDraft = drafts.computeIfAbsent(key.id) {
        val files = DraftFiles(uploads, scope, { known?.bool(RESIZE) ?: true }, intake::normalize)
        MessageDraft(key, scope, files, ContextDraft(scope, { repo.shell.value?.environment?.environmentId }, { files.state.value.files.size }, repo::hasAsset), settings, intake::text)
    }

    /** The draft that holds a file, for the preview of its chip. */
    fun holding(fileKey: String): MessageDraft? = drafts.values.firstOrNull { d -> d.files.state.value.files.any { it.key == fileKey } }

    private companion object { const val RESIZE = "fondation.mobile.resizeImages" }
}
