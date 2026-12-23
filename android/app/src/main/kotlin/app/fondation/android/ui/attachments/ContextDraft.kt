package app.fondation.android.ui.attachments

import app.fondation.android.data.FondationRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.BytesOptions
import uniffi.fondation_client_core.ComposerContextRecord
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.RequestMethod
import uniffi.fondation_client_core.collectComposerContexts
import uniffi.fondation_client_core.composerContextInfo

/** What a paste of context could not do, for its alert. */
sealed interface ContextProblem {
    /** The draft is full: the paste is taken back. */
    data object Full : ContextProblem
    /** One more by hand does not fit. */
    data object TooMany : ContextProblem
    /** Links without their content, and nothing else in the text. */
    data object Empty : ContextProblem
    /** [files]: some attachments are not on this machine. [threads]: titles of threads of another one. */
    data class Partly(val files: Boolean, val threads: List<String>) : ContextProblem
}

data class ContextState(val chips: List<ComposerContextReference> = emptyList(), val checking: Int = 0, val problem: ContextProblem? = null)

/** The context chips of one draft: terminal output, a thread, a skill, a passage of a page. */
class ContextDraft(private val scope: CoroutineScope, private val environmentId: () -> String?, private val fileCount: () -> Int, private val hasAsset: suspend (String) -> Boolean) {
    private val _state = MutableStateFlow(ContextState())
    val state: StateFlow<ContextState> = _state.asStateFlow()

    fun add(record: ComposerContextRecord): Boolean {
        if (_state.value.chips.size + fileCount() >= MAX) { _state.update { it.copy(problem = ContextProblem.TooMany) }; return false }
        _state.update { s -> s.copy(chips = s.chips.filter { it.contextId != record.contextId } + reference(record)) }
        return true
    }

    fun remove(contextId: String) = _state.update { s -> s.copy(chips = s.chips.filter { it.contextId != contextId }) }
    fun clear(sent: List<ComposerContextReference>) = _state.update { s -> s.copy(chips = s.chips - sent.toSet()) }
    fun dismissProblem() = _state.update { it.copy(problem = null) }

    /** The links of every chip, one per line: "Copy context" of the draft, and the top of the message. */
    fun links(): String = _state.value.chips.joinToString("\n") { it.record?.let { r -> composerContextInfo(r).link } ?: "[Context: unavailable](fondation-context://v1/${it.contextId})" }

    /** The text of the field once its new links became chips; [before] when the paste is taken back. */
    fun paste(before: String, after: String): String {
        if (after.length <= before.length || MARK !in after) return after
        val found = collectComposerContexts(after)
        if (found.references.isEmpty()) return after
        if (_state.value.chips.size + fileCount() + found.references.size > MAX) { _state.update { it.copy(problem = ContextProblem.Full) }; return before }
        if (found.references.all { it.record == null } && found.rest.isBlank()) { _state.update { it.copy(problem = ContextProblem.Empty) }; return before }
        val known = _state.value.chips.map { it.contextId }.toSet()
        val new = found.references.filter { it.contextId !in known }.distinctBy { it.contextId }
        _state.update { it.copy(chips = it.chips + new, checking = it.checking + 1) }
        scope.launch {
            try { check(new) } finally { _state.update { it.copy(checking = it.checking - 1) } }
        }
        return found.rest
    }

    private suspend fun check(new: List<ComposerContextReference>) {
        val here = environmentId()
        val elsewhere = new.filter { r -> r.record?.kind == "thread" && r.record?.environmentId.let { it != null && here != null && it != here } }
        val gone = new.filter { r -> r.record?.attachmentHash?.let { !hasAsset(it) } == true }
        val lost = (elsewhere + gone).map { it.contextId }.toSet()
        if (lost.isNotEmpty()) _state.update { s -> s.copy(chips = s.chips.map { if (it.contextId in lost) reference(it.record!!.copy(unavailable = true)) else it }) }
        if (lost.isNotEmpty() || new.any { it.record == null }) _state.update { s ->
            s.copy(problem = ContextProblem.Partly(gone.isNotEmpty() || new.any { it.record == null }, elsewhere.map { it.record?.title ?: "Thread" }))
        }
    }

    companion object {
        const val MAX = 100
        private const val MARK = "](fondation-context://v1/"

        fun reference(record: ComposerContextRecord): ComposerContextReference {
            val ok = record.unavailable != true
            return ComposerContextReference(record.contextId, record, if (ok) composerContextInfo(record).label else "Unavailable context", ok)
        }
    }
}

/** The machine still serves a file. Its bytes are not kept. */
suspend fun FondationRepository.hasAsset(hash: String): Boolean =
    call { requestBytes(RequestMethod.HEAD, "/api/assets/$hash", emptyList(), null, BytesOptions(anyStatus = true), null) }.getOrNull()?.status?.toInt()?.let { it in 200..299 } == true
