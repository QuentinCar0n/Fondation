package app.fondation.android.ui.attachments

import android.Manifest
import android.app.Activity
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.draganddrop.dragAndDropTarget
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draganddrop.DragAndDropEvent
import androidx.compose.ui.draganddrop.DragAndDropTarget
import androidx.compose.ui.draganddrop.toAndroidDragEvent
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.drawOutline
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.AlertButton
import app.fondation.android.ui.components.FondationAlert
import app.fondation.android.ui.message.media.uriOf
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import java.io.File
import java.util.UUID

/** What opens the pickers of the system. */
class Pickers(val camera: () -> Unit, val photos: () -> Unit, val files: () -> Unit)

fun Context.activity(): Activity? { var c: Context? = this; while (c is ContextWrapper) { if (c is Activity) return c; c = c.baseContext }; return null }

fun openAppSettings(context: Context) {
    runCatching { context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
}

/** The camera, the photos and the files of the phone, whose picks go to the draft. */
@Composable
fun rememberPickers(draft: DraftFiles, intake: FileIntake): Pickers {
    val context = LocalContext.current
    var shot by rememberSaveable { mutableStateOf<String?>(null) }
    var denied by remember { mutableStateOf(false) }
    val take = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { taken ->
        val file = shot?.let(::File)
        shot = null
        if (taken && file != null) draft.take { intake.camera(file) } else file?.delete()
    }
    val shoot = {
        // In the folder the app may lend: the camera writes there.
        val file = File(File(context.cacheDir, "shared/${UUID.randomUUID()}").apply { mkdirs() }, "Photo.jpg")
        shot = file.path
        if (runCatching { take.launch(uriOf(context, file)) }.isFailure) denied = true
    }
    // The app declares the permission for its code scanner: the system then asks for it here too.
    val allow = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { if (it) shoot() else denied = true }
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(10)) { uris -> if (uris.isNotEmpty()) draft.take { intake.photos(uris) } }
    val files = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris -> if (uris.isNotEmpty()) draft.take { intake.documents(uris) } }
    if (denied) FondationAlert(
        stringResource(R.string.camera_needed), stringResource(R.string.camera_denied), { denied = false }, listOf(AlertButton(stringResource(R.string.open_settings)) { openAppSettings(context) }), stringResource(R.string.cancel),
    )
    return remember(draft) {
        Pickers(
            camera = {
                when {
                    !context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) -> denied = true
                    context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED -> shoot()
                    else -> allow.launch(Manifest.permission.CAMERA)
                }
            },
            photos = { photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)) },
            files = { files.launch(arrayOf("*/*")) },
        )
    }
}

/** The clipboard holds a file or a picture. Its content is not read: the system says nothing to the user. */
fun clipboardHasFile(context: Context): Boolean {
    val about = context.getSystemService(ClipboardManager::class.java).primaryClipDescription ?: return false
    return (0 until about.mimeTypeCount).any { i -> about.getMimeType(i).let { it != ClipDescription.MIMETYPE_TEXT_PLAIN && it != ClipDescription.MIMETYPE_TEXT_HTML && it != ClipDescription.MIMETYPE_TEXT_INTENT } }
}

fun clipboardFiles(context: Context): List<Uri> {
    val clip = context.getSystemService(ClipboardManager::class.java).primaryClip ?: return emptyList()
    return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
}

/** Files dropped on the composer, from this app or from the one beside it. */
@OptIn(ExperimentalFoundationApi::class)
fun Modifier.dropFiles(shape: Shape, onDrop: (List<Uri>) -> Unit): Modifier = composed {
    val context = LocalContext.current
    val haptics = rememberHaptics()
    val drop by rememberUpdatedState(onDrop)
    var over by remember { mutableStateOf(false) }
    val accent = Fondation.colors.primary
    val size by animateFloatAsState(if (over && !LocalMotion.current.reduced) 1.025f else 1f, LocalMotion.current.bounce(), label = "drop")
    val label = rememberTextMeasurer().measure(stringResource(R.string.drop_to_attach), Type.scaled(14, FontWeight.SemiBold))
    val target = remember {
        object : DragAndDropTarget {
            override fun onEntered(event: DragAndDropEvent) { over = true; haptics.play(HapticLevel.Select) }
            override fun onExited(event: DragAndDropEvent) { over = false }
            override fun onEnded(event: DragAndDropEvent) { over = false }
            override fun onDrop(event: DragAndDropEvent): Boolean {
                over = false
                val drag = event.toAndroidDragEvent()
                context.activity()?.requestDragAndDropPermissions(drag)
                val uris = drag.clipData?.let { clip -> (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri } }.orEmpty()
                if (uris.isNotEmpty()) drop(uris)
                return uris.isNotEmpty()
            }
        }
    }
    dragAndDropTarget({ event -> event.toAndroidDragEvent().clipDescription.let { d -> (0 until (d?.mimeTypeCount ?: 0)).any { !d.getMimeType(it).startsWith("text/") } } }, target)
        .scale(size).drawWithContent {
            drawContent()
            if (over) {
                val outline = shape.createOutline(this.size, layoutDirection, this)
                drawOutline(outline, accent.copy(alpha = 0.16f))
                drawOutline(outline, accent, style = Stroke(2.dp.toPx(), pathEffect = PathEffect.dashPathEffect(floatArrayOf(7.dp.toPx(), 5.dp.toPx()))))
                drawText(label, accent, androidx.compose.ui.geometry.Offset((this.size.width - label.size.width) / 2, (this.size.height - label.size.height) / 2))
            }
        }
}
