package app.fondation.android.ui.attachments

import android.graphics.ImageDecoder
import android.text.format.Formatter
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.slideInVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.MediaLoader
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.glass
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.rgb
import app.fondation.android.ui.thread.rows.symbolOf
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.AttachmentKind
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.attachmentLook

private val ChipShape = RoundedCornerShape(14.dp)
private const val THUMB = 180

/** "Uploading 42%": the whole part, never 100 before the machine answered. */
internal fun percent(part: Float): Int = (part.coerceIn(0f, 1f) * 100).toInt()

/** The context of the draft, its files, then the pictures being read, on one line that follows its end. */
@Composable
fun AttachmentStrip(
    state: DraftFilesState, files: DraftFiles, media: MediaLoader?, floating: Boolean, onOpen: (DraftFile) -> Unit, modifier: Modifier = Modifier,
    contexts: List<ComposerContextReference> = emptyList(), context: @Composable (ComposerContextReference) -> Unit = {},
) {
    val count = contexts.size + state.files.size + state.preparing
    if (count == 0) return
    val haptics = rememberHaptics()
    val list = rememberLazyListState()
    var seen by remember { mutableStateOf(count) }
    LaunchedEffect(count) {
        if (count > seen) { haptics.play(HapticLevel.Tap); list.animateScrollToItem(count - 1) }
        seen = count
    }
    val motion = LocalMotion.current
    LazyRow(modifier.testTag("fd.attachments").fillMaxWidth(), list, PaddingValues(start = 16.dp, end = 16.dp, top = 6.dp), horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        items(contexts, key = { "context:${it.contextId}" }) { Box(Modifier.animateItem(motion.fade(), motion.bounce(), motion.fade())) { context(it) } }
        items(state.files, key = { it.key }) { file ->
            Box(Modifier.animateItem(motion.fade(), motion.bounce(), motion.fade()).padding(vertical = 8.dp)) {
                Entering(!files.isNew(file.key)) {
                    val thumb = thumb(file, files, media)
                    AttachmentChip(file, thumb, floating, { if (file.phase is FilePhase.Failed) files.retry(file.key) else if (file.ref != null) onOpen(file) }, { files.remove(file.key) })
                }
            }
        }
        items(state.preparing, key = { "preparing:$it" }) {
            val label = stringResource(R.string.preparing_pasted_image)
            Box(Modifier.size(60.dp).background(Fondation.colors.overlay.copy(alpha = 0.07f), ChipShape).clearAndSetSemantics { contentDescription = label }, Alignment.Center) { Spinner(size = 20) }
        }
    }
}

/** A chip that was just added grows from the bottom; one that was there stands still. */
@Composable
private fun Entering(there: Boolean, content: @Composable () -> Unit) {
    val reduced = LocalMotion.current.reduced
    val shown = remember { MutableTransitionState(there).apply { targetState = true } }
    val enter = if (reduced) fadeIn(tween(200)) else fadeIn() + scaleIn(LocalMotion.current.bounce(), 0.25f, TransformOrigin(0.5f, 1f)) + slideInVertically(LocalMotion.current.bounce()) { it / 2 }
    AnimatedVisibility(shown, enter = enter) { content() }
}

/** The small picture of an image: from the copy here, else from the machine. */
@Composable
private fun thumb(file: DraftFile, files: DraftFiles, media: MediaLoader?): ImageBitmap? {
    if (!file.isImage) return null
    return produceState(files.thumbs[file.key], file.key, file.ref) {
        if (value != null) return@produceState
        value = withContext(Dispatchers.IO) {
            file.local?.takeIf { it.exists() }?.let(::smallPicture) ?: file.ref?.let { ref -> runCatching { media?.assetPicture(ref.hashBlake3, THUMB)?.image }.getOrNull() }
        }?.also { files.thumbs[file.key] = it }
    }.value
}

internal fun smallPicture(file: java.io.File): ImageBitmap? = runCatching {
    ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
        val side = minOf(info.size.width, info.size.height).coerceAtLeast(1)
        val factor = (THUMB.toFloat() / side).coerceAtMost(1f)
        decoder.setTargetSize((info.size.width * factor).toInt().coerceAtLeast(1), (info.size.height * factor).toInt().coerceAtLeast(1))
    }.asImageBitmap()
}.getOrNull()

/** One file: a square picture, or a card with its kind, its name and its size. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun AttachmentChip(file: DraftFile, thumb: ImageBitmap?, floating: Boolean, onTap: () -> Unit, onRemove: () -> Unit) {
    val c = Fondation.colors
    val look = remember(file.name, file.mime) { attachmentLook(file.name, file.mime) }
    val phase = file.phase
    val failed = phase is FilePhase.Failed
    val name = if (look.kind == AttachmentKind.AUDIO && file.name.startsWith("raw-audio")) stringResource(R.string.audio) else file.name
    val spoken = when (phase) {
        is FilePhase.Uploading -> stringResource(R.string.uploading_named, file.name, percent(phase.part))
        FilePhase.Failed -> stringResource(R.string.retry_uploading, file.name)
        is FilePhase.Ready -> stringResource(R.string.open_named, file.name)
    }
    val reason = stringResource(R.string.upload_failed)
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    val scale by animateFloatAsState(if (pressed && !LocalMotion.current.reduced) 0.94f else 1f, LocalMotion.current.bounce(), label = "chip")
    var menu by remember { mutableStateOf(false) }
    val tap = { if (phase !is FilePhase.Uploading) onTap() }
    // Room for the remove button, which stands over the corner.
    Box(Modifier.padding(end = 6.dp, top = 6.dp)) {
        Box(
            Modifier.testTag("fd.attachment").scale(scale).clip(ChipShape)
                .combinedClickable(source, null, onLongClick = { if (phase is FilePhase.Ready) menu = true }, onClick = tap)
                .clearAndSetSemantics { contentDescription = spoken; role = Role.Button; if (failed) stateDescription = reason; onClick { tap(); true } }
                .then(if (floating) Modifier.glass(ChipShape) else Modifier.background(c.overlay.copy(alpha = 0.07f)))
                .border(if (failed) 1.5.dp else 1.dp, if (failed) c.danger.copy(alpha = 0.85f) else c.overlay.copy(alpha = 0.1f), ChipShape),
        ) {
            if (look.kind == AttachmentKind.IMAGE) Box(Modifier.size(60.dp), Alignment.Center) {
                if (thumb != null) Image(thumb, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                else Box(Modifier.fillMaxSize().background(c.overlay.copy(alpha = 0.08f)), Alignment.Center) { Symbol(Sym.Photo, 18, tint = c.muted) }
                PhaseVeil(phase, 28)
            } else Row(Modifier.heightIn(min = 60.dp).padding(start = 10.dp, end = 14.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
                val tint = rgb(look.tint)
                Box(Modifier.size(40.dp).clip(RoundedCornerShape(10.dp)).background(tint.copy(alpha = 0.18f)), Alignment.Center) {
                    Symbol(symbolOf(look.symbol, Sym.File), 16, tint = tint)
                    PhaseVeil(phase, 24)
                }
                Column(Modifier.widthIn(max = 118.dp), Arrangement.spacedBy(2.dp)) {
                    Text(name, style = Type.scaled(13, FontWeight.SemiBold), color = c.fg, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                    Text(subtitle(file, look.badge), style = Type.scaled(11), color = if (failed) c.danger else c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
        RemoveButton(file.name, onRemove)
        DropdownMenu(menu, { menu = false }, containerColor = c.popover) {
            DropdownMenuItem({ Text(stringResource(R.string.preview), style = Type.dynamic(16), color = c.fg) }, { menu = false; onTap() }, leadingIcon = { Symbol(Sym.Eye, 16, tint = c.fg) })
            DropdownMenuItem({ Text(stringResource(R.string.remove), style = Type.dynamic(16), color = c.danger) }, { menu = false; onRemove() }, leadingIcon = { Symbol(Sym.Delete, 16, tint = c.danger) })
        }
    }
}

@Composable
private fun subtitle(file: DraftFile, badge: String): String = when (val p = file.phase) {
    is FilePhase.Uploading -> if (p.part > 0.02f) stringResource(R.string.uploading_percent, percent(p.part)) else stringResource(R.string.uploading)
    FilePhase.Failed -> stringResource(R.string.failed_tap_to_retry)
    is FilePhase.Ready -> if (file.bytes > 0) "$badge · ${fileSize(file.bytes)}" else badge
}

/** "1.2 MB", with the units of 1000 of the Files app. */
@Composable
fun fileSize(bytes: Long): String = Formatter.formatShortFileSize(LocalContext.current, bytes)

@Composable
private fun BoxScope.PhaseVeil(phase: FilePhase, size: Int) {
    val fresh = (phase as? FilePhase.Ready)?.fresh == true
    when {
        phase is FilePhase.Uploading -> Box(Modifier.matchParentSize().background(Color.Black.copy(alpha = 0.38f)), Alignment.Center) { ProgressRing(phase.part, Modifier.size(size.dp)) }
        phase is FilePhase.Failed -> Box(Modifier.matchParentSize().background(Fondation.colors.danger.copy(alpha = 0.35f)), Alignment.Center) { Symbol(Sym.Refresh, size * 0.55f, tint = Color.White) }
    }
    AnimatedVisibility(fresh, Modifier.matchParentSize(), enter = fadeIn(), exit = fadeOut(tween(450))) {
        Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.25f)), Alignment.Center) {
            Box(Modifier.size((size * 0.75f).dp).background(rgb(0x34C759), CircleShape), Alignment.Center) { Symbol(Sym.Check, size * 0.45f, tint = Color.White) }
        }
    }
}

/** Part of a file sent: an arc from the top; it turns while nothing is known. */
@Composable
fun ProgressRing(part: Float, modifier: Modifier = Modifier) {
    val known = part > 0.02f
    val shown by animateFloatAsState(if (known) part else 0.28f, tween(300), label = "part")
    val turn = if (known || LocalMotion.current.reduced) 0f
    else rememberInfiniteTransition(label = "ring").animateFloat(0f, 360f, infiniteRepeatable(tween(900, easing = LinearEasing), RepeatMode.Restart), label = "turn").value
    Canvas(modifier) {
        val stroke = Stroke(3.dp.toPx(), cap = StrokeCap.Round)
        val inset = stroke.width / 2
        val box = Size(size.width - stroke.width, size.height - stroke.width)
        drawCircle(Color.White.copy(alpha = 0.28f), box.minDimension / 2, style = Stroke(stroke.width))
        drawArc(Color.White, -90f + turn, 360f * shown.coerceAtMost(1f), false, Offset(inset, inset), box, style = stroke)
    }
}

@Composable
private fun BoxScope.RemoveButton(name: String, onRemove: () -> Unit) {
    val label = stringResource(R.string.remove_named, name)
    Box(Modifier.align(Alignment.TopEnd).offset(12.dp, (-12).dp).size(36.dp).pressable(onRemove).semantics { contentDescription = label }, Alignment.Center) {
        Box(Modifier.size(20.dp).background(Color.Black.copy(alpha = 0.72f), CircleShape).border(1.dp, Color.White.copy(alpha = 0.18f), CircleShape), Alignment.Center) { Symbol(Sym.Close, 9, tint = Color.White) }
    }
}

/** Why something was left out: in line, under the chips, gone after 6 seconds. */
@Composable
fun AttachmentNotice(text: String?, onDismiss: () -> Unit) {
    var last by remember { mutableStateOf("") }
    if (text != null) last = text
    val c = Fondation.colors
    val orange = rgb(0xFF9500)
    AnimatedVisibility(text != null, enter = fadeIn() + slideInVertically { it }, exit = fadeOut()) {
        Row(
            Modifier.testTag("fd.attachment.notice").padding(start = 12.dp, end = 12.dp, top = 10.dp).background(orange.copy(alpha = 0.12f), RoundedCornerShape(12.dp)).border(1.dp, orange.copy(alpha = 0.25f), RoundedCornerShape(12.dp))
                .padding(start = 10.dp, top = 7.dp, bottom = 7.dp, end = 4.dp),
            Arrangement.spacedBy(8.dp),
        ) {
            Symbol(Sym.Error, 13, Modifier.padding(top = 1.dp), orange)
            Text(last, Modifier.weight(1f), style = Type.scaled(12), color = c.fg.copy(alpha = 0.85f))
            val label = stringResource(R.string.dismiss)
            Box(Modifier.size(28.dp).pressable(onDismiss).semantics { contentDescription = label }, Alignment.Center) { Symbol(Sym.Close, 10, tint = c.muted) }
        }
    }
}
