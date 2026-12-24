package app.fondation.android.ui.pairing

import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.graphics.Rect
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.FileProvider
import app.fondation.android.R
import app.fondation.android.data.AccountRepository
import app.fondation.android.data.AccountState
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.chats.PagedMenu
import app.fondation.android.ui.components.AccountAvatar
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import java.io.ByteArrayOutputStream
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.fondation_client_core.AccountProfile
import uniffi.fondation_client_core.AvatarCrop
import uniffi.fondation_client_core.avatarCropLayout
import uniffi.fondation_client_core.avatarFallback

/** Largest side a photo is opened at. */
private const val OPEN_SIDE = 3000
private const val VIEWPORT = 300

/** The photo kept on the phone; null shows the initials. */
@Composable
fun rememberAvatar(file: File?): ImageBitmap? {
    val image by produceState<ImageBitmap?>(null, file) {
        value = file?.let { f -> withContext(Dispatchers.IO) { runCatching { ImageDecoder.decodeBitmap(ImageDecoder.createSource(f)).asImageBitmap() }.getOrNull() } }
    }
    return image
}

/** The photo of the account, or its initials on their color. */
@Composable
fun ProfileAvatar(state: AccountState, size: Number, modifier: Modifier = Modifier) {
    val p = state.overview?.profile
    val fallback = remember(p?.displayName, p?.email, p?.id) { avatarFallback(p?.displayName.orEmpty(), p?.email.orEmpty(), p?.id.orEmpty()) }
    AccountAvatar(fallback.initials, p?.id.orEmpty(), size.toFloat().dp, modifier, rememberAvatar(state.avatar))
}

private suspend fun openPhoto(context: Context, uri: Uri): Bitmap? = withContext(Dispatchers.IO) {
    runCatching {
        ImageDecoder.decodeBitmap(ImageDecoder.createSource(context.contentResolver, uri)) { decoder, info, _ ->
            val most = maxOf(info.size.width, info.size.height)
            if (most > OPEN_SIDE) decoder.setTargetSize(maxOf(1, info.size.width * OPEN_SIDE / most), maxOf(1, info.size.height * OPEN_SIDE / most))
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        }
    }.getOrNull()
}

@Composable
fun ProfilePhotoButton(state: AccountState, profile: AccountProfile, account: AccountRepository) {
    val c = Fondation.colors
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var menu by remember { mutableStateOf(false) }
    var photo by remember { mutableStateOf<Bitmap?>(null) }
    val open = { uri: Uri -> scope.launch { openPhoto(context, uri)?.let { photo = it } ?: account.photoUnreadable() } }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { it?.let(open) }
    val shotFile = remember { File(context.cacheDir, "photos/profile.jpg") }
    val shot = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { taken -> if (taken) open(Uri.fromFile(shotFile)) }
    val camera = remember { context.packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_CAMERA_ANY) }
    // The app declares the camera for the pairing code: the system then wants the permission for a photo too.
    val allow = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted -> if (granted) runCatching { shot.launch(photoUri(context, shotFile)) } }
    val label = stringResource(if (profile.avatarEtag == null) R.string.account_photo_add else R.string.account_photo_change)
    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(Modifier.pressable({ menu = true }, label = label).semantics(mergeDescendants = true) { contentDescription = label }) {
            ProfileAvatar(state, 96)
            if (state.avatarBusy) Box(Modifier.size(96.dp).background(Color.Black.copy(alpha = 0.35f), CircleShape), Alignment.Center) { Spinner(color = Color.White) }
            Box(Modifier.align(Alignment.BottomEnd).offset(2.dp, 2.dp).size(31.dp).background(c.groupedCard, CircleShape).border(3.dp, c.screen, CircleShape), Alignment.Center) {
                Symbol(Sym.CameraFilled, 12, tint = c.fg)
            }
            val choose = stringResource(R.string.account_photo_choose)
            val take = stringResource(R.string.account_photo_take)
            val remove = stringResource(R.string.account_photo_remove)
            PagedMenu(menu, { menu = false }) {
                buildList {
                    add(MenuItem(choose, Sym.Photo) { pick.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) })
                    if (camera) add(MenuItem(take, Sym.Camera) { allow.launch(android.Manifest.permission.CAMERA) })
                    if (profile.avatarEtag != null) add(MenuItem(remove, Sym.Delete, destructive = true) { account.launch { removePhoto() } })
                }
            }
        }
        state.avatarError?.let { Text(it, Modifier.pressable(account::avatarErrorSeen), style = Type.dynamic(12), color = c.danger) }
    }
    photo?.let { image ->
        Dialog({ photo = null }, DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
            CropPage(image, onCancel = { photo = null }) { jpeg -> photo = null; account.launch { setPhoto(jpeg) } }
        }
    }
}

private fun photoUri(context: Context, file: File): Uri {
    file.parentFile?.mkdirs()
    return FileProvider.getUriForFile(context, "${context.packageName}.files", file)
}

/** "Move and Scale": the photo behind a round window, one finger moves it, two zoom. */
@Composable
fun CropPage(photo: Bitmap, onCancel: () -> Unit, onUse: (ByteArray) -> Unit) {
    val c = Fondation.colors
    val scope = rememberCoroutineScope()
    val image = remember(photo) { photo.asImageBitmap() }
    var layout by remember(photo) { mutableStateOf(avatarCropLayout(AvatarCrop(photo.width.toDouble(), photo.height.toDouble(), VIEWPORT.toDouble(), 1.0, 0.0, 0.0))) }
    var working by remember { mutableStateOf(false) }
    fun change(edit: (AvatarCrop) -> AvatarCrop) { layout = avatarCropLayout(edit(layout.crop)) }
    Column(Modifier.fillMaxSize().background(c.screen).safeDrawingPadding(), horizontalAlignment = Alignment.CenterHorizontally) {
        SheetHeader(stringResource(R.string.account_photo_move))
        Column(Modifier.weight(1f), Arrangement.spacedBy(24.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
            val area = stringResource(R.string.account_photo_area)
            Canvas(
                Modifier.size(VIEWPORT.dp).clipToBounds().semantics { contentDescription = area }
                    .pointerInput(photo) {
                        detectTransformGestures { _, pan, zoom, _ -> change { it.copy(zoom = it.zoom * zoom, offsetX = it.offsetX + pan.x / density, offsetY = it.offsetY + pan.y / density) } }
                    },
            ) {
                val w = (layout.shownWidth * density).toFloat()
                val h = (layout.shownHeight * density).toFloat()
                val at = Offset((size.width - w) / 2 + (layout.crop.offsetX * density).toFloat(), (size.height - h) / 2 + (layout.crop.offsetY * density).toFloat())
                drawImage(image, dstOffset = IntOffset(at.x.toInt(), at.y.toInt()), dstSize = IntSize(w.toInt(), h.toInt()))
                val outside = Path().apply {
                    fillType = PathFillType.EvenOdd
                    addRect(androidx.compose.ui.geometry.Rect(Offset.Zero, Size(size.width, size.height)))
                    addOval(androidx.compose.ui.geometry.Rect(Offset.Zero, Size(size.width, size.height)))
                }
                drawPath(outside, Color.Black.copy(alpha = 0.5f))
                drawCircle(Color.White, size.minDimension / 2 - 0.75.dp.toPx(), style = Stroke(1.5.dp.toPx()))
            }
            Row(Modifier.widthIn(max = VIEWPORT.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                val zoom = stringResource(R.string.account_photo_zoom)
                Symbol(Sym.ZoomOut, 15, tint = c.muted)
                Slider(
                    layout.crop.zoom.toFloat(), { v -> change { it.copy(zoom = v.toDouble()) } }, Modifier.weight(1f).semantics { contentDescription = zoom }, valueRange = 1f..6f,
                    colors = SliderDefaults.colors(thumbColor = c.primary, activeTrackColor = c.primary, inactiveTrackColor = c.chip),
                )
                Symbol(Sym.ZoomIn, 15, tint = c.muted)
            }
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 12.dp), Arrangement.SpaceBetween) {
            LinkButton(stringResource(R.string.cancel), onCancel, weight = androidx.compose.ui.text.font.FontWeight.Normal)
            LinkButton(stringResource(R.string.account_photo_use), {
                working = true
                val cut = layout
                scope.launch { onUse(withContext(Dispatchers.Default) { cutJpeg(photo, Rect(cut.x.toInt(), cut.y.toInt(), (cut.x + cut.width).toInt(), (cut.y + cut.height).toInt()), cut.uploadSide.toInt()) }) }
            }, enabled = !working)
        }
    }
}

/** A square JPEG without the data of the camera, a transparent photo on white. */
internal fun cutJpeg(photo: Bitmap, from: Rect, side: Int): ByteArray {
    val out = Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888)
    android.graphics.Canvas(out).apply {
        drawColor(android.graphics.Color.WHITE)
        drawBitmap(photo, from, Rect(0, 0, side, side), android.graphics.Paint(android.graphics.Paint.FILTER_BITMAP_FLAG))
    }
    return ByteArrayOutputStream().also { out.compress(Bitmap.CompressFormat.JPEG, 90, it) }.toByteArray()
}
