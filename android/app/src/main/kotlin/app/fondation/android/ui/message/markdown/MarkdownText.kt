package app.fondation.android.ui.message.markdown

import android.util.LruCache
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.AnnotatedString
import app.fondation.android.ui.theme.LocalTextSettings
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.MarkdownDocument
import uniffi.fondation_client_core.MarkdownOptions
import uniffi.fondation_client_core.markdownDocument
import uniffi.fondation_client_core.markdownInline

/** The skills and the models a text may name. The thread screen gives those of its project. */
val LocalMarkdownOptions = compositionLocalOf { MarkdownOptions(renderMath = true, skills = emptyList(), models = emptyList(), linkModels = true) }

private val documents = LruCache<Pair<String, MarkdownOptions>, MarkdownDocument>(200)

/**
 * A whole text of Markdown, for any screen: a plan, a description, a release note. It is read off
 * the main thread and kept, so coming back to it draws it at once. The replies of a thread go
 * through the feed, which reads them before they show.
 */
@Composable
fun MarkdownText(text: String, modifier: Modifier = Modifier, style: MessageStyle = rememberMessageStyle()) {
    val given = LocalMarkdownOptions.current
    val math = LocalTextSettings.current.renderMath
    val options = remember(given, math) { given.copy(renderMath = math) }
    val document by produceState(documents.get(text to options), text, options) {
        val known = documents.get(text to options)
        value = known ?: withContext(Dispatchers.Default) { markdownDocument(text, options) }.also { documents.put(text to options, it) }
    }
    document?.let { MarkdownBlocks(it.blocks, it.images, style, modifier.fillMaxWidth()) }
}

/** One line of inline Markdown, without links to tap: the summary of a card. */
@Composable
fun rememberInlineMarkdown(text: String, style: MessageStyle): AnnotatedString {
    val options = LocalMarkdownOptions.current
    val colors = MessageColors.current
    val code = androidx.compose.ui.text.TextStyle(fontSize = style.units(style.size - 1.5f))
    return remember(text, options, style, colors) { annotated(markdownInline(text, options), style, code, colors, null) }
}
