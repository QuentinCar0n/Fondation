package app.fondation.android.ui.message.media

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.message.markdown.LocalMessageHost
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.MarkdownMediaCandidate
import uniffi.fondation_client_core.MarkdownMediaSource
import uniffi.fondation_client_core.markdownMediaSource

/** Widest picture or video of a message. */
internal val MediaWidth = 420.dp

private val VideoTypes = setOf("mp4", "mov", "m4v", "webm")
private val AudioTypes = setOf("mp3", "m4a", "wav", "aac", "aif", "aiff", "caf", "flac", "ogg", "opus")
private val FileTypes = setOf(
    "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "zip", "gz", "tar", "txt", "rtf", "csv", "json", "md", "log", "html", "xml", "yaml", "yml",
)

internal fun extension(url: String): String = url.substringBefore('?').substringBefore('#').substringAfterLast('/').substringAfterLast('.', "").lowercase()

/** The name of a media, readable: no percent codes. */
internal fun mediaName(url: String): String = android.net.Uri.decode(url.substringBefore('?').substringBefore('#').trimEnd('/').substringAfterLast('/')).orEmpty()

/** An image line of a reply: a picture, a video, a sound, or a link to a document. */
@Composable
fun MediaBlock(alt: String, url: String, gallery: List<String>) {
    val candidate = remember(url) { markdownMediaSource(url) }
    val type = extension(url)
    val file = type in FileTypes
    val audio = type in AudioTypes
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        when {
            candidate == null && !file -> Unavailable()
            type in VideoTypes && candidate != null -> VideoPreview(url, candidate, alt.ifEmpty { stringResource(R.string.markdown_video) })
            audio && candidate != null -> AudioPreview(url, candidate, alt)
            file -> FileLine(url, candidate, alt)
            candidate != null -> ImageLine(candidate, url, alt, gallery)
        }
        if (alt.isNotEmpty() && !file && !audio) SelectionContainer { Text(alt, style = Type.scaled(12), color = Fondation.colors.muted) }
    }
}

@Composable
private fun ImageLine(candidate: MarkdownMediaCandidate, url: String, alt: String, gallery: List<String>) {
    var open by rememberSaveable { mutableStateOf(false) }
    ImageTile(candidate, url, alt.ifEmpty { stringResource(R.string.markdown_image) }) { open = true }
    if (open) ImageViewer(gallery.ifEmpty { listOf(url) }, url, alt) { open = false }
}

@Composable
private fun Unavailable() {
    Box(Modifier.widthIn(max = MediaWidth).fillMaxWidth().height(56.dp).background(Fondation.colors.muted.copy(alpha = 0.12f), RoundedCornerShape(10.dp)), Alignment.Center) {
        Text(stringResource(R.string.image_unavailable), style = Type.scaled(12), color = Fondation.colors.muted)
    }
}

/** A document: its name as a link that opens the file. */
@Composable
private fun FileLine(url: String, candidate: MarkdownMediaCandidate?, alt: String) {
    val name = mediaName(url).ifEmpty { alt.ifEmpty { stringResource(R.string.open_file) } }
    val label = stringResource(R.string.open_named, name)
    val open = rememberMediaOpen(url, candidate?.source)
    Text(
        name, Modifier.fillMaxWidth().clickable(onClick = open).semantics { contentDescription = label }, style = Type.scaled(15), color = MessageColors.link,
    )
}

/** A web address opens in the browser, a file of the machine in the file viewer. */
@Composable
internal fun rememberMediaOpen(url: String, source: MarkdownMediaSource?): () -> Unit {
    val host = LocalMessageHost.current
    val uri = androidx.compose.ui.platform.LocalUriHandler.current
    return remember(url, source, host) {
        { if (source is MarkdownMediaSource.Web) runCatching { uri.openUri(source.url) } else host.openFile((source as? MarkdownMediaSource.Host)?.path ?: url) }
    }
}
