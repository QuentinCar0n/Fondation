package app.fondation.android.ui.message.media

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.widget.MediaController
import android.widget.VideoView
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import app.fondation.android.R
import app.fondation.android.data.MediaException
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.message.markdown.LocalMessageHost
import app.fondation.android.ui.shell.LocalGraph
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.MarkdownMediaCandidate
import uniffi.fondation_client_core.MarkdownMediaSource

/** The first picture of a video, at most 840 pixels wide. Null: it cannot be read. */
private suspend fun poster(file: File): Bitmap? = withContext(Dispatchers.IO) {
    runCatching { MediaMetadataRetriever().use { it.setDataSource(file.path); it.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 840, 840) } }.getOrNull()
}

/** A video of a reply. It is copied to the phone first: one of the machine cannot play from there. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun VideoPreview(url: String, candidate: MarkdownMediaCandidate, label: String) {
    val host = LocalMessageHost.current
    val denied = candidate.source is MarkdownMediaSource.Host && !host.canReadFiles
    val file = rememberMediaFile(candidate.source)
    var image by remember(url) { mutableStateOf<Bitmap?>(null) }
    var ready by remember(url) { mutableStateOf<File?>(null) }
    var failed by remember(url) { mutableStateOf(denied) }
    var attempt by remember(url) { mutableIntStateOf(0) }
    var playing by rememberSaveable { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    LaunchedEffect(url, attempt) {
        if (denied) return@LaunchedEffect
        try { val f = file(); image = poster(f); if (image == null) failed = true else ready = f } catch (_: MediaException) { failed = true }
    }
    val shape = RoundedCornerShape(10.dp)
    val deniedText = stringResource(R.string.video_denied)
    val spoken = when {
        denied -> "$label. $deniedText"
        failed -> "$label. " + stringResource(R.string.video_unavailable)
        image == null -> stringResource(R.string.loading_video)
        else -> stringResource(R.string.play_named, label)
    }
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(
            Modifier.widthIn(max = MediaWidth).fillMaxWidth().aspectRatio(16f / 9f).clip(shape).background(Fondation.colors.muted.copy(alpha = 0.12f))
                .combinedClickable(remember { MutableInteractionSource() }, null, onLongClickLabel = stringResource(R.string.media_actions), onLongClick = { menu = true }) { if (ready != null) playing = true }
                .semantics { contentDescription = spoken },
            Alignment.Center,
        ) {
            image?.let { Image(it.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
            when {
                failed -> Column(Modifier.fillMaxSize().background(Color.Black).padding(horizontal = 16.dp), Arrangement.Center, Alignment.CenterHorizontally) {
                    Text(if (denied) deniedText else stringResource(R.string.video_unavailable), style = Type.scaled(13), color = Color.White.copy(alpha = 0.8f), textAlign = TextAlign.Center)
                    val retry = stringResource(R.string.retry_video)
                    if (!denied) LinkButton(stringResource(R.string.retry), { failed = false; attempt++ }, Modifier.semantics { contentDescription = retry }, size = 13, color = Color.White)
                }
                image == null -> Spinner(color = Color.White)
                else -> Box(Modifier.size(48.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape), Alignment.Center) { Symbol(Sym.Play, 20, tint = Color.White) }
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            SaveVideo(url, candidate, file, enabled = ready != null)
            Box {
                SymbolButton(Sym.More, stringResource(R.string.media_actions), { menu = true }, box = 44)
                DropdownMenu(menu, { menu = false }, containerColor = Fondation.colors.popover) { VideoMenu(url, candidate, file, ready != null) { menu = false } }
            }
        }
    }
    ready?.takeIf { playing }?.let { VideoPlayer(it) { playing = false } }
}

/** The bytes of a video or a sound. One of the machine is a file of the project: the route of the pictures refuses it. */
@Composable
internal fun rememberMediaFile(source: MarkdownMediaSource): suspend () -> File {
    val media = LocalGraph.current.media
    val host = LocalMessageHost.current
    return remember(source, host) {
        {
            val project = host.projectId
            if (source is MarkdownMediaSource.Host && project != null) media.projectFile(project, host.relativePath(source.path)) else media.original(source, host.threadId)
        }
    }
}

@Composable
private fun SaveVideo(url: String, candidate: MarkdownMediaCandidate, file: suspend () -> File, enabled: Boolean) {
    val c = Fondation.colors
    val actions = rememberMediaActions()
    val saving = MediaJobs.running[url] == MediaJob.Save
    val saved = MediaJobs.saved[url] == true
    val spoken = stringResource(if (saved) R.string.saved_to_photos else if (saving) R.string.saving_video else R.string.save_video)
    Row(
        Modifier.heightIn(min = 44.dp).pressable({ actions.save(url, candidate.fileName, true, file) }, enabled = enabled && MediaJobs.running[url] == null).semantics { contentDescription = spoken },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            Modifier.background(c.muted.copy(alpha = 0.14f), CircleShape).border(1.dp, c.muted.copy(alpha = 0.2f), CircleShape).padding(horizontal = 12.dp, vertical = 6.dp),
            Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            if (saving) Spinner(size = 12) else Symbol(if (saved) Sym.Check else Sym.Download, 12, tint = c.fg)
            Text(stringResource(if (saving) R.string.saving else if (saved) R.string.saved else R.string.save), style = Type.scaled(12, FontWeight.Medium), color = c.fg)
        }
    }
}

@Composable
private fun VideoMenu(url: String, candidate: MarkdownMediaCandidate, file: suspend () -> File, ready: Boolean, onDone: () -> Unit) {
    val host = LocalMessageHost.current
    val copy = rememberCopy()
    val actions = rememberMediaActions()
    val job = MediaJobs.running[url]
    val source = candidate.source
    if (source is MarkdownMediaSource.Web) MediaItem(stringResource(R.string.copy_url)) { onDone(); copy(source.url) }
    else {
        val path = (source as? MarkdownMediaSource.Host)?.path ?: (source as MarkdownMediaSource.Local).path
        MediaItem(stringResource(R.string.copy_full_path)) { onDone(); copy(host.fullPath(path)) }
        MediaItem(stringResource(R.string.copy_relative_path)) { onDone(); copy(host.relativePath(path)) }
        MediaItem(stringResource(R.string.open_in_file_viewer)) { onDone(); host.openFile(path) }
    }
    MediaItem(stringResource(if (job == MediaJob.Save) R.string.saving_video else R.string.save_video), ready && job == null) { actions.save(url, candidate.fileName, true, file); onDone() }
    MediaItem(stringResource(if (job == MediaJob.Share) R.string.opening_share_sheet else R.string.share), ready && job == null) { actions.share(url, candidate.fileName, file); onDone() }
}

@Composable
private fun VideoPlayer(file: File, onClose: () -> Unit) {
    var started by remember { mutableStateOf(false) }
    val loading = stringResource(R.string.loading_video)
    FullScreenCover(onClose) {
        Box(Modifier.fillMaxSize().background(Color.Black), Alignment.Center) {
            AndroidView(
                { context ->
                    VideoView(context).apply {
                        setMediaController(MediaController(context).also { it.setAnchorView(this) })
                        setVideoPath(file.path)
                        setOnPreparedListener { started = true; start() }
                    }
                },
                onRelease = { it.stopPlayback() },
            )
            if (!started) Spinner(Modifier.semantics { contentDescription = loading }, color = Color.White)
            Box(Modifier.align(Alignment.TopEnd).safeDrawingPadding().padding(16.dp)) {
                Box(Modifier.background(Color.Black.copy(alpha = 0.5f), CircleShape)) { SymbolButton(Sym.Close, stringResource(R.string.close), onClose, size = 16, box = 44, tint = Color.White) }
            }
        }
    }
}
