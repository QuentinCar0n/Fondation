package app.fondation.android.ui.message.media

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.min
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.data.MediaException
import app.fondation.android.data.MediaMeta
import app.fondation.android.data.Picture
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.components.shimmer
import app.fondation.android.ui.message.markdown.LocalMessageHost
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.shell.LocalGraph
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.MarkdownMediaCandidate
import uniffi.fondation_client_core.MarkdownMediaError
import uniffi.fondation_client_core.MarkdownMediaSource
import uniffi.fondation_client_core.markdownMediaWidth

private val MaxHeight = 520.dp
private const val LARGE_BYTES = 1_500_000L
internal val TilePixels: Int by lazy { markdownMediaWidth(1_260u).toInt() }

/**
 * A picture in its true proportions from the first frame when the machine gives its size, else
 * 4:3. A tap opens the viewer, a long press its menu.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ImageTile(candidate: MarkdownMediaCandidate, url: String, label: String, onOpen: () -> Unit) {
    val media = LocalGraph.current.media
    val host = LocalMessageHost.current
    val source = candidate.source
    val thread = host.threadId
    var picture by remember(url) { mutableStateOf(media.cached(source, thread, TilePixels)) }
    var meta by remember(url) { mutableStateOf<MediaMeta?>(null) }
    var failure by remember(url) { mutableStateOf<MarkdownMediaError?>(null) }
    var attempt by remember(url) { mutableIntStateOf(0) }
    val shown = remember(url) { Animatable(if (picture == null) 0f else 1f) }
    val reduced = LocalMotion.current.reduced
    LaunchedEffect(url, thread, attempt) {
        if (picture != null) return@LaunchedEffect
        try {
            meta = media.meta(source, thread)
            picture = media.picture(source, thread, TilePixels)
            if (reduced) shown.snapTo(1f) else shown.animateTo(1f, tween(250))
        } catch (e: MediaException) {
            failure = e.error
        }
    }
    failure?.let {
        ErrorTile(candidate, label, it) { media.forget(source, thread); failure = null; attempt++ }
        return
    }
    val known = meta?.takeIf { it.width > 0 && it.height > 0 }?.let { it.width to it.height } ?: picture?.size?.let { it.width to it.height } ?: media.knownSize(source, thread)?.let { it.width to it.height }
    val ratio = known?.let { it.first.toFloat() / it.second } ?: (4f / 3f)
    val natural = known?.let { with(LocalDensity.current) { it.first.toDp() } } ?: MediaWidth
    val width = min(min(MediaWidth, maxOf(natural, 48.dp)), MaxHeight * ratio)
    val shape = RoundedCornerShape(12.dp)
    val ink = MessageColors.current.ink
    var menu by remember { mutableStateOf(false) }
    val haptics = rememberHaptics()
    val loading = stringResource(R.string.loading_named, label)
    Box {
        Box(
            Modifier.widthIn(max = width).fillMaxWidth().aspectRatio(ratio).clip(shape).border(Dimens.hairline, ink.copy(alpha = 0.08f), shape)
                .combinedClickable(
                    remember { MutableInteractionSource() }, null, onLongClickLabel = stringResource(R.string.media_actions), onLongClick = { haptics.play(HapticLevel.Tap); menu = true },
                ) { if (picture != null) onOpen() }
                .semantics { contentDescription = if (picture == null) loading else label },
        ) {
            if (shown.value < 1f) Placeholder()
            picture?.let { Image(it.image, null, Modifier.fillMaxSize().alpha(shown.value), contentScale = ContentScale.Fit) }
            if (picture == null && (meta?.bytes ?: 0) > LARGE_BYTES) {
                val part by remember(url) { media.progress(source, thread) }.collectAsStateWithLifecycle()
                part?.let { ProgressRing(it) }
            }
        }
        DropdownMenu(menu, { menu = false }, containerColor = Fondation.colors.popover) { ImageMenu(candidate, url, picture) { menu = false } }
    }
}

@Composable
private fun BoxScope.Placeholder() {
    Box(Modifier.matchParentSize().background(Fondation.colors.muted.copy(alpha = 0.12f)).shimmer(MessageColors.current.ink.copy(alpha = 0.13f)), Alignment.Center) {
        Symbol(Sym.Photo, 20, tint = Fondation.colors.muted.copy(alpha = 0.45f))
    }
}

@Composable
private fun BoxScope.ProgressRing(part: Float) {
    val ink = MessageColors.current.ink
    val label = stringResource(R.string.downloading_image) + ", " + stringResource(R.string.data_percent, (part * 100).toInt())
    Box(Modifier.align(Alignment.BottomEnd).padding(8.dp).background(Fondation.colors.popover.copy(alpha = 0.85f), CircleShape).padding(8.dp).semantics { contentDescription = label }) {
        Canvas(Modifier.size(22.dp)) {
            val line = Stroke(2.5.dp.toPx(), cap = StrokeCap.Round)
            drawCircle(ink.copy(alpha = 0.15f), style = line)
            drawArc(ink.copy(alpha = 0.6f), -90f, 360 * part.coerceAtLeast(0.03f), false, style = line)
        }
    }
}

@Composable
private fun ErrorTile(candidate: MarkdownMediaCandidate, label: String, error: MarkdownMediaError, onRetry: () -> Unit) {
    val c = Fondation.colors
    val media = LocalGraph.current.media
    val thread = LocalMessageHost.current.threadId
    val scope = rememberCoroutineScope()
    var opening by remember { mutableStateOf(false) }
    val spoken = stringResource(R.string.image_failed_spoken, label, error.message)
    Row(
        Modifier.widthIn(max = MediaWidth).fillMaxWidth().background(c.muted.copy(alpha = 0.08f), RoundedCornerShape(12.dp)).padding(8.dp).semantics { contentDescription = spoken },
        Arrangement.spacedBy(10.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.size(34.dp).background(c.muted.copy(alpha = 0.12f), RoundedCornerShape(8.dp)), Alignment.Center) { Symbol(Sym.Photo, 17, tint = c.muted) }
        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
            Text(candidate.fileName, style = Type.scaled(13, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            Text(error.message, style = Type.scaled(11), color = c.muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        CapsuleButton(stringResource(R.string.retry), onRetry, kind = ButtonKind.Secondary, size = 12, horizontal = 10, vertical = 6)
        val source = candidate.source
        if (source is MarkdownMediaSource.Host && error.reason != "outside-workspace") {
            CapsuleButton(
                stringResource(if (opening) R.string.opening else R.string.open_on_mac),
                { opening = true; scope.launch { media.openOnHost(source.path, thread); opening = false } },
                kind = ButtonKind.Secondary, size = 12, horizontal = 10, vertical = 6, enabled = !opening,
            )
        }
    }
}

/** The long press menu of a picture. */
@Composable
private fun ImageMenu(candidate: MarkdownMediaCandidate, url: String, picture: Picture?, onDone: () -> Unit) {
    val host = LocalMessageHost.current
    val copy = rememberCopy()
    val media = LocalGraph.current.media
    val actions = rememberMediaActions()
    val source = candidate.source
    val job = MediaJobs.running[url]
    host.attach?.let { attach ->
        MediaItem(stringResource(R.string.add_to_chat), enabled = job == null && picture != null) { onDone(); attach(candidate.fileName) { media.original(source, host.threadId) } }
    }
    if (source is MarkdownMediaSource.Web) MediaItem(stringResource(R.string.copy_url)) { onDone(); copy(source.url) }
    else {
        val path = (source as? MarkdownMediaSource.Host)?.path ?: (source as MarkdownMediaSource.Local).path
        MediaItem(stringResource(R.string.copy_full_path)) { onDone(); copy(host.fullPath(path)) }
        MediaItem(stringResource(R.string.copy_relative_path)) { onDone(); copy(host.relativePath(path)) }
        MediaItem(stringResource(R.string.open_in_file_viewer)) { onDone(); host.openFile(path) }
    }
    MediaItem(stringResource(if (job == MediaJob.Save) R.string.saving_image else R.string.save_image), enabled = job == null && picture != null) {
        actions.save(url, candidate.fileName, video = false) { media.original(source, host.threadId) }; onDone()
    }
    MediaItem(stringResource(if (job == MediaJob.Share) R.string.opening_share_sheet else R.string.share), enabled = job == null) {
        actions.share(url, candidate.fileName) { media.original(source, host.threadId) }; onDone()
    }
}

@Composable
internal fun MediaItem(label: String, enabled: Boolean = true, onClick: () -> Unit) =
    DropdownMenuItem(text = { Text(label, style = Type.scaled(16), color = Fondation.colors.fg.copy(alpha = if (enabled) 1f else 0.5f)) }, enabled = enabled, onClick = onClick)
