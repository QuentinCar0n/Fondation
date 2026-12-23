package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.MediaException
import app.fondation.android.data.Picture
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.media.saveToDownloads
import app.fondation.android.ui.message.media.sharedFile
import app.fondation.android.ui.message.media.viewFile
import app.fondation.android.ui.shell.LocalGraph
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.TimelineAttachment
import uniffi.fondation_client_core.attachmentLook

/** The files of a message, under its bubble: the pictures in one line, then a card for each other file. */
@Composable
internal fun MessageAttachments(files: List<TimelineAttachment>) {
    val context = LocalContext.current
    val media = LocalGraph.current.media
    val scope = rememberCoroutineScope()
    var failed by remember { mutableStateOf(false) }
    val open: (TimelineAttachment) -> Unit = { a ->
        scope.launch {
            val shown = try {
                val file = media.asset(a.asset.hashBlake3)
                viewFile(context, sharedFile(context, a.asset.filename) { file.copyTo(it, true) }, a.asset.mime)
            } catch (_: MediaException) { false }
            if (!shown) failed = true
        }
    }
    val (images, others) = files.partition { it.isImage }
    if (images.isNotEmpty()) Row(Modifier.horizontalScroll(rememberScrollState()), Arrangement.spacedBy(6.dp)) { images.forEach { Thumbnail(it) { open(it) } } }
    others.forEach { FileCard(it) { open(it) } }
    if (failed) InfoAlert(stringResource(R.string.attachment_failed), stringResource(R.string.attachment_unavailable)) { failed = false }
}

@Composable
private fun Thumbnail(file: TimelineAttachment, onOpen: () -> Unit) {
    val c = Fondation.colors
    val media = LocalGraph.current.media
    var picture by remember(file.asset.hashBlake3) { mutableStateOf<Picture?>(null) }
    LaunchedEffect(file.asset.hashBlake3) { picture = try { media.assetPicture(file.asset.hashBlake3, 192) } catch (_: MediaException) { null } }
    val shape = RoundedCornerShape(12.dp)
    Box(
        Modifier.size(64.dp).pressable(onOpen).clip(shape).background(c.muted.copy(alpha = 0.12f)).border(1.dp, c.muted.copy(alpha = 0.3f), shape).semantics { contentDescription = file.accessibilityLabel },
        Alignment.Center,
    ) { picture?.let { Image(it.image, null, Modifier.size(64.dp), contentScale = ContentScale.Crop) } ?: Symbol(Sym.Photo, 17, tint = c.muted) }
}

@Composable
private fun FileCard(file: TimelineAttachment, onOpen: () -> Unit) {
    val c = Fondation.colors
    val context = LocalContext.current
    val media = LocalGraph.current.media
    val scope = rememberCoroutineScope()
    val name = file.asset.filename
    val look = remember(name, file.asset.mime) { attachmentLook(name, file.asset.mime) }
    val tint = rgb(look.tint)
    var downloaded by rememberSaveable(file.asset.hashBlake3) { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val radius = RoundedCornerShape(12.dp)
    Row(Modifier.background(c.panel.card, radius).padding(start = 6.dp, end = 8.dp, top = 6.dp, bottom = 6.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        Box(Modifier.size(30.dp).background(tint.copy(alpha = 0.16f), RoundedCornerShape(8.dp)), Alignment.Center) { Symbol(symbolOf(look.symbol, Sym.FileFilled), 13, tint = tint) }
        Text(
            name, Modifier.weight(1f, fill = false).pressable(onOpen).semantics { contentDescription = file.accessibilityLabel; stateDescription = file.value },
            style = Type.scaled(12), color = c.fg, maxLines = 1, overflow = TextOverflow.MiddleEllipsis,
        )
        Text("${look.badge} · ${file.size}", style = Type.scaled(11), color = c.muted, maxLines = 1)
        SymbolButton(
            if (downloaded) Sym.Check else Sym.SaveBelow, stringResource(if (downloaded) R.string.downloaded_named else R.string.download_named, name),
            { scope.launch { try { downloaded = saveToDownloads(context, media.asset(file.asset.hashBlake3), name); failed = !downloaded } catch (_: MediaException) { failed = true } } },
            size = 11, box = 24, tint = c.muted, enabled = !downloaded,
        )
    }
    // The iPhone says nothing when a download fails.
    if (failed) InfoAlert(stringResource(R.string.save_file_failed), stringResource(R.string.attachment_unavailable)) { failed = false }
}
