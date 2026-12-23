package app.fondation.android.ui.attachments

import android.content.Context
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.shape.CircleShape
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
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.center
import androidx.compose.ui.geometry.toRect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.toSize
import app.fondation.android.R
import app.fondation.android.data.MediaLoader
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.media.shareFiles
import app.fondation.android.ui.message.media.sharedFile
import app.fondation.android.ui.message.media.viewFile
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Type
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A copy another app may open, under the name of the file. */
suspend fun namedCopy(context: Context, file: File, name: String): File = sharedFile(context, name.ifBlank { "attachment" }) { file.copyTo(it, true) }

/** A file of the draft, over the whole screen. A document opens in an app of the phone. */
@Composable
fun AttachmentPreview(file: DraftFile, thumb: ImageBitmap?, media: MediaLoader, onRemove: () -> Unit, onClose: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var tries by remember { mutableIntStateOf(0) }
    var local by remember { mutableStateOf<File?>(null) }
    var image by remember { mutableStateOf<ImageBitmap?>(null) }
    var failed by remember { mutableStateOf(false) }
    var noViewer by remember { mutableStateOf(false) }
    val open = { f: File -> noViewer = !viewFile(context, f, file.mime) }
    LaunchedEffect(file.key, tries) {
        failed = false
        try {
            val source = file.local?.takeIf { it.exists() } ?: media.asset(requireNotNull(file.ref).hashBlake3)
            local = namedCopy(context, source, file.name)
            if (file.isImage) image = withContext(Dispatchers.IO) { fullPicture(source) } ?: error("not a picture") else if (tries == 0) open(local!!)
        } catch (e: CancellationException) { throw e } catch (_: Exception) { failed = true }
    }
    Box(Modifier.testTag("fd.attachment.preview").fillMaxSize().background(Color.Black)) {
        val shown = image ?: thumb.takeIf { file.isImage && !failed }
        when {
            failed -> Message(stringResource(R.string.could_not_open, file.name), stringResource(R.string.try_again), { tries++ }, Modifier.align(Alignment.Center))
            shown != null -> ZoomImage(shown)
            !file.isImage && local != null -> Message(if (noViewer) stringResource(R.string.no_app_for_format) else file.name, stringResource(R.string.open_in_viewer), { local?.let(open) }, Modifier.align(Alignment.Center), warning = noViewer)
            else -> Spinner(Modifier.align(Alignment.Center), 28, Color.White)
        }
        Row(Modifier.fillMaxWidth().statusBarsPadding().padding(horizontal = 14.dp, vertical = 6.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
            Glass(Sym.Close, stringResource(R.string.done), onClick = onClose)
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                Text(file.name, style = Type.scaled(14, FontWeight.SemiBold), color = Color.White, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                Text(stringResource(R.string.draft_attachment, fileSize(file.bytes)), style = Type.scaled(11), color = Color.White.copy(alpha = 0.7f), maxLines = 1)
            }
            Glass(Sym.Share, stringResource(R.string.share), local != null) { local?.let { f -> scope.launch { shareFiles(context, listOf(f)) } } }
            Glass(Sym.Delete, stringResource(R.string.remove_from_draft)) { onClose(); onRemove() }
        }
    }
}

@Composable
private fun Message(text: String, action: String, onAction: () -> Unit, modifier: Modifier, warning: Boolean = true) =
    Column(modifier.padding(32.dp), Arrangement.spacedBy(10.dp), Alignment.CenterHorizontally) {
        Symbol(if (warning) Sym.Warning else Sym.FileText, 28, tint = Color.White.copy(alpha = 0.7f))
        Text(text, style = Type.scaled(15, FontWeight.SemiBold), color = Color.White, textAlign = TextAlign.Center)
        CapsuleButton(action, onAction, kind = ButtonKind.Secondary, size = 15)
    }

@Composable
private fun Glass(symbol: Sym, label: String, enabled: Boolean = true, onClick: () -> Unit) =
    Box(Modifier.size(44.dp).alpha(if (enabled) 1f else 0.5f).pressable(onClick, enabled = enabled).background(Color.White.copy(alpha = 0.16f), CircleShape).semantics { contentDescription = label }, Alignment.Center) { Symbol(symbol, 15, tint = Color.White) }

private fun fullPicture(file: File): ImageBitmap? = runCatching {
    android.graphics.ImageDecoder.decodeBitmap(android.graphics.ImageDecoder.createSource(file)) { d, info, _ ->
        val factor = 4096f / maxOf(info.size.width, info.size.height)
        if (factor < 1f) d.setTargetSize((info.size.width * factor).toInt(), (info.size.height * factor).toInt())
    }.asImageBitmap()
}.getOrNull()

/** Where a zoomed picture stands. The point under the fingers does not move, and its edges stay out of the screen. */
internal fun zoomed(offset: Offset, scale: Float, next: Float, point: Offset, center: Offset): Offset {
    val from = point - center
    val moved = from - (from - offset) * (next / scale)
    return Offset(moved.x.coerceIn(-center.x * (next - 1), center.x * (next - 1)), moved.y.coerceIn(-center.y * (next - 1), center.y * (next - 1)))
}

/** Pinch from 1 to 5 times, two taps for 2.5 times where the finger is. */
@Composable
fun ZoomImage(image: ImageBitmap) {
    var scale by remember { mutableStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    val label = stringResource(R.string.image)
    Image(
        image, label,
        Modifier.fillMaxSize().pointerInput(Unit) {
            detectTapGestures(onDoubleTap = { p ->
                val next = if (scale > 1.01f) 1f else 2.5f
                offset = zoomed(offset, scale, next, p, size.toSize().center)
                scale = next
            })
        }.pointerInput(Unit) {
            awaitEachGesture {
                awaitFirstDown(requireUnconsumed = false)
                do {
                    val event = awaitPointerEvent()
                    val two = event.changes.count { it.pressed } > 1
                    if (two || scale > 1f) {
                        val next = (scale * event.calculateZoom()).coerceIn(1f, 5f)
                        val point = event.calculateCentroid(useCurrent = false).takeIf { it != Offset.Unspecified } ?: size.toSize().toRect().center
                        offset = zoomed(offset + event.calculatePan(), scale, next, point, size.toSize().center)
                        scale = next
                        event.changes.forEach { it.consume() }
                    }
                } while (event.changes.any { it.pressed })
            }
        }.graphicsLayer { scaleX = scale; scaleY = scale; translationX = offset.x; translationY = offset.y },
        contentScale = ContentScale.Fit,
    )
}
