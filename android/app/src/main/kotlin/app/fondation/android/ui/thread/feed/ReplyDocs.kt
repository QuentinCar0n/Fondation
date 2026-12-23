package app.fondation.android.ui.thread.feed

import androidx.compose.runtime.Immutable
import uniffi.fondation_client_core.MarkdownBlock
import uniffi.fondation_client_core.MarkdownDocument
import uniffi.fondation_client_core.MarkdownLargePreview
import uniffi.fondation_client_core.MarkdownOptions
import uniffi.fondation_client_core.MarkdownStream
import uniffi.fondation_client_core.MarkdownUpdate
import uniffi.fondation_client_core.markdownDocument
import uniffi.fondation_client_core.markdownLargePreview

/** A reply read as Markdown. A block that did not change is the same object as before. */
@Immutable
class ReplyDoc(
    val blocks: List<MarkdownBlock>,
    /** Addresses of the pictures, in order: the pages of the viewer. */
    val images: List<String> = emptyList(),
    /** A text too large to format at once: its beginning as plain text stands in [blocks]' place. */
    val large: MarkdownLargePreview? = null,
)

/** The Markdown reader, so that a test can count the calls. */
interface MarkdownReader {
    fun document(text: String, options: MarkdownOptions): MarkdownDocument
    fun preview(text: String): MarkdownLargePreview?
    fun stream(options: MarkdownOptions): (String) -> MarkdownUpdate
}

object CoreMarkdown : MarkdownReader {
    override fun document(text: String, options: MarkdownOptions) = markdownDocument(text, options)
    override fun preview(text: String) = markdownLargePreview(text)
    override fun stream(options: MarkdownOptions): (String) -> MarkdownUpdate = MarkdownStream(options)::update
}

/**
 * The replies of a thread, read once and off the main thread. A reply being written keeps its
 * stream: only its last blocks are read again. Used by one thread at a time (the feed).
 */
class ReplyDocs(private val reader: MarkdownReader = CoreMarkdown) {
    private class Held(val text: String, val doc: ReplyDoc, val stream: ((String) -> MarkdownUpdate)?)

    private val held = HashMap<String, Held>()
    private var options = MarkdownOptions(renderMath = true, skills = emptyList(), models = emptyList(), linkModels = true)

    /** True when every reply must be read again. */
    fun setOptions(next: MarkdownOptions): Boolean {
        if (next == options) return false
        options = next
        held.clear()
        return true
    }

    fun doc(itemId: String, text: String, streaming: Boolean): ReplyDoc {
        val before = held[itemId]
        if (before != null && before.text == text && (streaming || before.stream == null)) return before.doc
        val stream = before?.stream ?: if (streaming) reader.stream(options) else null
        val next = when {
            stream != null -> Held(text, streamed(before?.doc, stream(text)), stream.takeIf { streaming })
            else -> Held(text, whole(text), null)
        }
        held[itemId] = next
        return next.doc
    }

    /** "Show full message" of a large text. */
    fun format(itemId: String, text: String) { held[itemId] = Held(text, parsed(text), null) }

    fun keepOnly(itemIds: Set<String>) { held.keys.retainAll(itemIds) }

    private fun whole(text: String): ReplyDoc =
        reader.preview(text)?.let { ReplyDoc(emptyList(), large = it) } ?: parsed(text)

    private fun parsed(text: String): ReplyDoc = reader.document(text, options).let { ReplyDoc(it.blocks, it.images) }

    private fun streamed(before: ReplyDoc?, update: MarkdownUpdate): ReplyDoc {
        val kept = before?.blocks.orEmpty().take(update.from.toInt())
        val blocks = kept + update.blocks
        return ReplyDoc(blocks, blocks.mapNotNull { (it as? MarkdownBlock.Image)?.url })
    }
}
