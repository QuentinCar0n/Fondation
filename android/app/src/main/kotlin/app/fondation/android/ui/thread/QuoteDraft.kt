package app.fondation.android.ui.thread

import uniffi.fondation_client_core.AssistantCitationSource
import uniffi.fondation_client_core.QuotePlace
import uniffi.fondation_client_core.assistantCitation
import uniffi.fondation_client_core.assistantCitationLink

/** The passage the next message answers. [place] is null when the marks of the text hide where it stands. */
data class QuoteDraft(val itemId: String, val text: String, val place: QuotePlace? = null, val comment: String = "") {
    /** What goes at the top of the message: the machine gives the agent the text it names. */
    fun link(environmentId: String, threadId: String): String {
        val bare = assistantCitation(AssistantCitationSource(environmentId, threadId, itemId), text, comment.trim().ifEmpty { null })
        val start = place?.start ?: 0L
        return assistantCitationLink(bare.copy(start = start, end = start + bare.end, prefix = place?.before.orEmpty(), suffix = place?.after.orEmpty()))
    }

    companion object {
        const val MAX_INPUT = 120_000
        const val MAX_COMMENT = 8_000
    }
}

/** A passage that stands several times in its message. */
data class QuoteChoices(val itemId: String, val text: String, val places: List<QuotePlace>)
