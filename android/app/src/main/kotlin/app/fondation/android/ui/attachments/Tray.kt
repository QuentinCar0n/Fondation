package app.fondation.android.ui.attachments

import android.Manifest
import android.content.ClipboardManager
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Size
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.glass
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** What the user lets the app see of the photos. */
enum class PhotoAccess { NotAsked, Full, Some, Denied }

private fun granted(context: Context, permission: String) = context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

internal fun photoPermissions(): Array<String> = when {
    Build.VERSION.SDK_INT >= 34 -> arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
    Build.VERSION.SDK_INT >= 33 -> arrayOf(Manifest.permission.READ_MEDIA_IMAGES)
    else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
}

private fun access(context: Context, asked: Boolean): PhotoAccess = when {
    granted(context, photoPermissions().first()) -> PhotoAccess.Full
    Build.VERSION.SDK_INT >= 34 && granted(context, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) -> PhotoAccess.Some
    asked -> PhotoAccess.Denied
    else -> PhotoAccess.NotAsked
}

/** The newest pictures of the phone. */
private suspend fun newestPhotos(context: Context, limit: Int): List<Uri> = withContext(Dispatchers.IO) {
    val table = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
    runCatching {
        context.contentResolver.query(table, arrayOf(MediaStore.Images.Media._ID), null, null, "${MediaStore.Images.Media.DATE_ADDED} DESC")?.use { c ->
            buildList { while (c.moveToNext() && size < limit) add(ContentUris.withAppendedId(table, c.getLong(0))) }
        }
    }.getOrNull().orEmpty()
}

class TrayActions(val room: Int, val pickers: Pickers, val onPhotos: (List<Uri>) -> Unit, val onPaste: () -> Unit, val onConnectors: (() -> Unit)?, val onSkills: (() -> Unit)?)

/** "Add to message": the newest photos, the camera, the files, then what an agent can use. */
@Composable
fun AttachmentTray(actions: TrayActions, onClose: () -> Unit) {
    val context = LocalContext.current
    val c = Fondation.colors
    var asked by rememberSaveable { mutableStateOf(false) }
    var round by remember { mutableIntStateOf(0) }
    val state = remember(asked, round) { access(context, asked) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { asked = true; round++ }
    val request = { ask.launch(photoPermissions()) }
    val photos by produceState<List<Uri>?>(null, state, round) { value = if (state == PhotoAccess.Full || state == PhotoAccess.Some) newestPhotos(context, 300) else null }
    var picked by remember { mutableStateOf(emptyList<Uri>()) }
    LaunchedEffect(photos) { photos?.let { all -> picked = picked.filter { it in all } } }
    var grid by rememberSaveable { mutableStateOf(false) }
    val limit = minOf(actions.room, 20)
    val haptics = rememberHaptics()
    val toggle = { uri: Uri -> haptics.play(HapticLevel.Select); picked = if (uri in picked) picked - uri else if (picked.size < limit) picked + uri else picked }
    val add: @Composable () -> Unit = {
        if (picked.isNotEmpty()) {
            val spoken = pluralStringResource(R.plurals.add_photos, picked.size, picked.size)
            CapsuleButton(stringResource(R.string.add_count, picked.size), { onClose(); actions.onPhotos(picked) }, Modifier.semantics { contentDescription = spoken }, size = 15, horizontal = 14, vertical = 7)
        }
    }
    if (grid) { PhotoGrid(state, photos, picked, toggle, request, add) { grid = false }; return }
    val run = { action: () -> Unit -> onClose(); action() }
    Column(Modifier.testTag("fd.tray").fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 12.dp).navigationBarsPadding(), Arrangement.spacedBy(14.dp)) {
        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
            Text(stringResource(R.string.title_add_to_message), Modifier.semantics { heading() }, style = Type.scaled(17, FontWeight.SemiBold), color = c.fg)
            add()
        }
        if (actions.room == 0) Box(Modifier.fillMaxWidth().heightIn(min = 60.dp), Alignment.Center) { Text(stringResource(R.string.attachment_limit_reached), style = Type.scaled(13), color = c.muted) }
        else RecentStrip(state, photos, picked, toggle, request)
        Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp)) {
            val open = actions.room > 0
            Tile(0, Sym.CameraFilled, stringResource(R.string.camera), stringResource(R.string.take_photo), open, Modifier.weight(1f)) { run(actions.pickers.camera) }
            Tile(1, Sym.PhotoStack, stringResource(R.string.photos), stringResource(R.string.photo_library), open, Modifier.weight(1f)) { grid = true }
            Tile(2, Sym.FolderFilled, stringResource(R.string.files), stringResource(R.string.choose_files), open, Modifier.weight(1f)) { run(actions.pickers.files) }
            if (rememberCanPaste()) Tile(3, Sym.PasteFilled, stringResource(R.string.paste), stringResource(R.string.paste), open, Modifier.weight(1f)) { run(actions.onPaste) }
        }
        val rows = listOfNotNull(actions.onConnectors?.let { Triple(R.string.connectors, Sym.Link, it) }, actions.onSkills?.let { Triple(R.string.skills, Sym.Wand, it) })
        if (rows.isNotEmpty()) Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).background(c.overlay.copy(alpha = 0.06f))) {
            rows.forEachIndexed { i, (title, symbol, action) ->
                if (i > 0) HorizontalDivider(Modifier.padding(start = 52.dp), 1.dp, c.border)
                Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).pressable({ run(action) }, pressedScale = 1f).padding(horizontal = 14.dp), Arrangement.spacedBy(14.dp), Alignment.CenterVertically) {
                    Box(Modifier.size(24.dp), Alignment.Center) { Symbol(symbol, 17, tint = c.fg) }
                    Text(stringResource(title), Modifier.weight(1f), style = Type.scaled(16), color = c.fg)
                    Symbol(Sym.Forward, 13, tint = c.chevron)
                }
            }
        }
    }
}

@Composable
private fun rememberCanPaste(): Boolean {
    val context = LocalContext.current
    var can by remember { mutableStateOf(clipboardHasFile(context)) }
    DisposableEffect(context) {
        val clipboard = context.getSystemService(ClipboardManager::class.java)
        val listener = ClipboardManager.OnPrimaryClipChangedListener { can = clipboardHasFile(context) }
        clipboard.addPrimaryClipChangedListener(listener)
        onDispose { clipboard.removePrimaryClipChangedListener(listener) }
    }
    return can
}

@Composable
private fun appear(index: Int, start: Float, delay: Int, step: Int): Pair<Float, Float> {
    val reduced = LocalMotion.current.reduced
    var there by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { there = true }
    val part by animateFloatAsState(if (there) 1f else 0f, tween(220, if (reduced) 0 else delay + index * step), label = "appear")
    return (if (reduced) 1f else start + (1f - start) * part) to part
}

@Composable
private fun Tile(index: Int, symbol: Sym, text: String, spoken: String, enabled: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val c = Fondation.colors
    val (scale, alpha) = appear(index, 0.6f, 50, 45)
    Column(
        modifier.scale(scale).alpha(alpha * if (enabled) 1f else 0.5f).heightIn(min = 74.dp).pressable(onClick, enabled = enabled).glass(RoundedCornerShape(18.dp)).semantics(mergeDescendants = true) { contentDescription = spoken }.padding(6.dp),
        Arrangement.spacedBy(6.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
    ) { Symbol(symbol, 21, tint = c.fg); Text(text, style = Type.scaled(12, FontWeight.Medium), color = c.fg, maxLines = 1) }
}

@Composable
private fun RecentStrip(state: PhotoAccess, photos: List<Uri>?, picked: List<Uri>, onToggle: (Uri) -> Unit, onAsk: () -> Unit) {
    val c = Fondation.colors
    val label = stringResource(R.string.recent_photos)
    val shape = RoundedCornerShape(16.dp)
    val quiet: @Composable (Int) -> Unit = { Box(Modifier.fillMaxWidth().height(96.dp).background(c.overlay.copy(alpha = 0.06f), shape), Alignment.Center) { Text(stringResource(it), style = Type.scaled(13), color = c.muted, textAlign = TextAlign.Center) } }
    when {
        state == PhotoAccess.NotAsked -> Box(Modifier.fillMaxWidth().height(96.dp).pressable(onAsk).background(c.overlay.copy(alpha = 0.06f), shape), Alignment.Center) { Text(stringResource(R.string.show_recent_photos), style = Type.scaled(14, FontWeight.Medium), color = c.primary) }
        state == PhotoAccess.Denied -> quiet(R.string.photo_access_off_short)
        photos == null -> Box(Modifier.fillMaxWidth().height(96.dp))
        photos.isEmpty() -> quiet(R.string.no_recent_photos)
        else -> LazyRow(Modifier.fillMaxWidth().height(96.dp).clip(shape).semantics { contentDescription = label }, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            items(photos.take(40), key = { it.toString() }) { uri -> PhotoCell(uri, picked.indexOf(uri), 288, 10, 22, 0.92f, Modifier.size(96.dp)) { onToggle(uri) } }
        }
    }
}

@Composable
private fun PhotoCell(uri: Uri, order: Int, pixels: Int, corner: Int, circle: Int, small: Float, modifier: Modifier, onClick: () -> Unit) {
    val c = Fondation.colors
    val context = LocalContext.current
    val picture by produceState<ImageBitmap?>(null, uri) { value = withContext(Dispatchers.IO) { runCatching { context.contentResolver.loadThumbnail(uri, Size(pixels, pixels), null).asImageBitmap() }.getOrNull() } }
    val on = order >= 0
    val scale by animateFloatAsState(if (on) small else 1f, LocalMotion.current.bounce(), label = "photo")
    val label = stringResource(R.string.photo)
    Box(modifier.scale(scale).clip(RoundedCornerShape(corner.dp)).pressable(onClick, pressedScale = 1f).background(c.overlay.copy(alpha = 0.08f)).semantics(mergeDescendants = true) { contentDescription = label; selected = on }) {
        picture?.let { Image(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
        if (on) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.2f)))
        Box(Modifier.align(Alignment.TopEnd).padding(5.dp).size(circle.dp).background(if (on) c.primary else Color.Black.copy(alpha = 0.25f), CircleShape).border(1.5.dp, Color.White, CircleShape), Alignment.Center) {
            if (on) Text("${order + 1}", style = Type.scaled(12, FontWeight.Bold), color = c.onPrimary)
        }
    }
}

@Composable
private fun PhotoGrid(state: PhotoAccess, photos: List<Uri>?, picked: List<Uri>, onToggle: (Uri) -> Unit, onAsk: () -> Unit, add: @Composable () -> Unit, onBack: () -> Unit) {
    val c = Fondation.colors
    val context = LocalContext.current
    BackHandler(onBack = onBack)
    Column(Modifier.testTag("fd.tray.grid").fillMaxWidth().height(520.dp)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
            SymbolButton(Sym.Back, stringResource(R.string.back), onBack, size = 17, box = 44, tint = c.fg)
            Text(stringResource(R.string.photos), Modifier.weight(1f).semantics { heading() }, style = Type.scaled(17, FontWeight.SemiBold), color = c.fg)
            add()
        }
        when (state) {
            PhotoAccess.NotAsked -> AccessCard(R.string.attach_from_library, R.string.attach_from_library_detail, R.string.allow_access, onAsk)
            PhotoAccess.Denied -> AccessCard(R.string.photo_access_off, R.string.photo_access_off_detail, R.string.open_settings) { openAppSettings(context) }
            else -> {
                if (state == PhotoAccess.Some) Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                    Symbol(Sym.Photo, 14, tint = c.muted)
                    Text(stringResource(R.string.shared_some_photos), Modifier.weight(1f), style = Type.scaled(13), color = c.muted)
                    LinkButton(stringResource(R.string.manage), onAsk, size = 14)
                }
                if (photos?.isEmpty() == true) Box(Modifier.fillMaxSize(), Alignment.Center) { Text(stringResource(R.string.no_photos), style = Type.scaled(14), color = c.muted) }
                else LazyVerticalGrid(GridCells.Fixed(3), Modifier.fillMaxSize(), horizontalArrangement = Arrangement.spacedBy(3.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    itemsIndexed(photos.orEmpty(), key = { _, uri -> uri.toString() }) { i, uri ->
                        val (scale, alpha) = appear(minOf(i, 18), 0.7f, 0, 25)
                        PhotoCell(uri, picked.indexOf(uri), 390, 4, 24, 0.94f, Modifier.aspectRatio(1f).scale(scale).alpha(alpha)) { onToggle(uri) }
                    }
                }
            }
        }
    }
}

@Composable
private fun AccessCard(title: Int, detail: Int, button: Int, onClick: () -> Unit) {
    val c = Fondation.colors
    Column(Modifier.fillMaxSize().padding(24.dp), Arrangement.spacedBy(12.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
        Symbol(Sym.PhotoStack, 44, tint = c.primary)
        Text(stringResource(title), style = Type.scaled(17, FontWeight.SemiBold), color = c.fg, textAlign = TextAlign.Center)
        Text(stringResource(detail), style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
        CapsuleButton(stringResource(button), onClick, Modifier.padding(top = 8.dp), size = 16, horizontal = 32)
    }
}
