package app.fondation.android.ui.message.media

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.MediaException
import app.fondation.android.data.Picture
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.message.markdown.LocalMessageHost
import app.fondation.android.ui.shell.LocalGraph
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.MarkdownMediaCandidate
import uniffi.fondation_client_core.MarkdownMediaSource
import uniffi.fondation_client_core.markdownGalleryJobKey
import uniffi.fondation_client_core.markdownMediaSource

/** The pictures of a message over the whole screen, one page each. */
@Composable
fun ImageViewer(urls: List<String>, start: String, alt: String, onClose: () -> Unit) {
    val entries = remember(urls) { urls.mapNotNull { url -> markdownMediaSource(url)?.let { url to it } } }
    val pager = rememberPagerState(entries.indexOfFirst { it.first == start }.coerceAtLeast(0)) { entries.size }
    val loaded = remember { mutableStateMapOf<Int, Picture>() }
    var zoomed by remember { mutableStateOf(false) }
    FullScreenCover(onClose) {
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            HorizontalPager(pager, Modifier.fillMaxSize(), userScrollEnabled = !zoomed, key = { entries[it].first + it }) { page ->
                ZoomPage(entries[page].second, active = pager.currentPage == page, onZoom = { if (pager.currentPage == page) zoomed = it }) { loaded[page] = it }
            }
            val page = pager.currentPage
            val entry = entries.getOrNull(page)
            Row(Modifier.fillMaxWidth().background(Color.Black.copy(alpha = 0.55f)).safeDrawingPadding().padding(horizontal = 4.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
                SymbolButton(Sym.Close, stringResource(R.string.close), onClose, size = 17, box = 44, tint = Color.White)
                val name = entry?.let { (url, m) -> if (url == start && alt.isNotEmpty()) alt else m.fileName } ?: stringResource(R.string.title_image)
                Text(
                    if (entries.size > 1) "$name  ${page + 1}/${entries.size}" else name, Modifier.weight(1f).semantics { heading() },
                    style = Type.scaled(17, FontWeight.SemiBold), color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center,
                )
                entry?.let { ViewerMenu(it.second, page, loaded[page]) }
            }
            if (entries.size > 1) Row(Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(bottom = 16.dp), Arrangement.spacedBy(8.dp)) {
                entries.indices.forEach { Box(Modifier.size(7.dp).background(Color.White.copy(alpha = if (it == page) 1f else 0.35f), CircleShape)) }
            }
        }
    }
}

@Composable
private fun ViewerMenu(media: MarkdownMediaCandidate, page: Int, picture: Picture?) {
    val loader = LocalGraph.current.media
    val thread = LocalMessageHost.current.threadId
    val host = LocalMessageHost.current
    val actions = rememberMediaActions()
    val copy = rememberCopy()
    val scope = rememberCoroutineScope()
    var open by remember { mutableStateOf(false) }
    val key = remember(page, media) { markdownGalleryJobKey(page.toUInt(), media.fileName) }
    val job = MediaJobs.running[key]
    val source = media.source
    Box {
        SymbolButton(Sym.More, stringResource(R.string.media_actions), { open = true }, size = 17, box = 44, tint = Color.White)
        DropdownMenu(open, { open = false }, containerColor = Fondation.colors.popover) {
            MediaItem(stringResource(if (job == MediaJob.Save) R.string.saving_image else R.string.save_image), picture != null && job == null) { actions.save(key, media.fileName, false) { loader.original(source, thread) }; open = false }
            MediaItem(stringResource(if (job == MediaJob.Share) R.string.opening_share_sheet else R.string.share), picture != null && job == null) { actions.share(key, media.fileName) { loader.original(source, thread) }; open = false }
            when (source) {
                is MarkdownMediaSource.Host -> {
                    MediaItem(stringResource(R.string.copy_full_path)) { copy(host.fullPath(source.path)); open = false }
                    MediaItem(stringResource(R.string.open_on_mac)) { scope.launch { loader.openOnHost(source.path, thread) }; open = false }
                }
                is MarkdownMediaSource.Local -> MediaItem(stringResource(R.string.copy_full_path)) { copy(source.path); open = false }
                is MarkdownMediaSource.Web -> MediaItem(stringResource(R.string.copy_url)) { copy(source.url); open = false }
            }
        }
    }
}

/** One picture: pinch from 1 to 8, double tap between 1 and 2.5, drag once zoomed. */
@Composable
private fun ZoomPage(media: MarkdownMediaCandidate, active: Boolean, onZoom: (Boolean) -> Unit, onLoaded: (Picture) -> Unit) {
    val loader = LocalGraph.current.media
    val thread = LocalMessageHost.current.threadId
    val preview = remember(media) { loader.cached(media.source, thread, TilePixels) }
    var full by remember(media) { mutableStateOf<Picture?>(null) }
    var failure by remember(media) { mutableStateOf<String?>(null) }
    LaunchedEffect(media) {
        preview?.let(onLoaded)
        try { full = loader.picture(media.source, thread, null).also(onLoaded) } catch (e: MediaException) { if (preview == null) failure = e.error.message }
    }
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    var size by remember { mutableStateOf(IntSize.Zero) }
    val motion = LocalMotion.current
    val scope = rememberCoroutineScope()
    fun put(next: Float, at: Offset) {
        scale = next.coerceIn(1f, 8f)
        val x = size.width * (scale - 1) / 2
        val y = size.height * (scale - 1) / 2
        offset = Offset(at.x.coerceIn(-x, x), at.y.coerceIn(-y, y))
        onZoom(scale > 1f)
    }
    LaunchedEffect(active) { if (!active) put(1f, Offset.Zero) }
    Box(
        Modifier.fillMaxSize().onSizeChanged { size = it }
            .pointerInput(media) {
                detectTapGestures(onDoubleTap = { tap ->
                    val from = scale
                    val to = if (from > 1f) 1f else 2.5f
                    val center = Offset(size.width / 2f, size.height / 2f)
                    val target = if (to == 1f) Offset.Zero else (center - tap) * (to - 1)
                    val start = offset
                    scope.launch { Animatable(0f).animateTo(1f, if (motion.reduced) tween(0) else tween(200)) { put(from + (to - from) * value, start + (target - start) * value) } }
                })
            }
            .pointerInput(media) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    do {
                        val event = awaitPointerEvent()
                        val zoom = event.calculateZoom()
                        if (event.changes.size > 1 || scale > 1f) {
                            put(scale * zoom, offset + event.calculatePan())
                            event.changes.forEach { if (it.positionChanged()) it.consume() }
                        }
                    } while (event.changes.any { it.pressed })
                }
            },
        Alignment.Center,
    ) {
        val shown = full ?: preview
        when {
            shown != null -> {
                Image(shown.image, media.fileName, Modifier.fillMaxSize().graphicsLayer { scaleX = scale; scaleY = scale; translationX = offset.x; translationY = offset.y }, contentScale = ContentScale.Fit)
                if (full == null) Spinner(Modifier.align(Alignment.BottomCenter).padding(bottom = 40.dp), color = Color.White)
            }
            failure != null -> Column(Modifier.padding(24.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
                Symbol(Sym.Photo, 28, tint = Color.White.copy(alpha = 0.6f))
                Text(failure!!, style = Type.scaled(13), color = Color.White.copy(alpha = 0.6f), textAlign = TextAlign.Center)
            }
            else -> Spinner(color = Color.White)
        }
    }
}
