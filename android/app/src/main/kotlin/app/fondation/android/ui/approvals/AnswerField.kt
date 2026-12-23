package app.fondation.android.ui.approvals

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.attachments.ContentTextField
import app.fondation.android.ui.attachments.FileIntake
import app.fondation.android.ui.attachments.pastedImages
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Radii
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.text
import uniffi.fondation_client_core.TurnAttachment

/** The free answer of a question, with the files that go with it. */
@Composable
fun AnswerField(requestId: String?, text: String, onText: (String) -> Unit, enabled: Boolean, files: QuestionFiles) {
    val c = Fondation.colors
    val context = LocalContext.current
    val intake = remember(context) { FileIntake(context) }
    val placeholder = stringResource(R.string.or_type_custom_answer)
    Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp)) {
        if (requestId != null) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                AddFiles(enabled, { uris -> files.add(requestId) { intake.photos(uris) { "image-${it + 1}" } } }, { uris -> files.add(requestId) { intake.documents(uris) } })
                if (files.uploading(requestId)) {
                    Spinner(size = 16)
                    Text(stringResource(R.string.preparing_attachment), style = Type.scaled(12), color = c.muted)
                }
            }
            val joined = files.of(requestId)
            if (joined.isNotEmpty()) Row(Modifier.horizontalScroll(rememberScrollState()), Arrangement.spacedBy(8.dp)) {
                joined.forEach { FileChip(it, enabled) { files.remove(requestId, it.hashBlake3) } }
            }
        }
        ContentTextField(
            text, onText, placeholder, Modifier.testTag("fd.question.answer").fillMaxWidth().background(c.groupedCard, RoundedCornerShape(Radii.card)).heightIn(min = 44.dp).padding(horizontal = 16.dp, vertical = 12.dp),
            enabled = enabled, maxLines = 5,
            onContent = if (requestId == null) null else { uris -> files.add(requestId, pasted = true) { pastedImages(context, intake, uris) } },
        )
    }
    val failure = files.failure
    if (failure != null) InfoAlert(failure.title.text(), failure.reasons.map { it.text() }.joinToString("\n\n"), files::dismissFailure)
}

@Composable
private fun AddFiles(enabled: Boolean, onPhotos: (List<Uri>) -> Unit, onFiles: (List<Uri>) -> Unit) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(10)) { if (it.isNotEmpty()) onPhotos(it) }
    val documents = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { if (it.isNotEmpty()) onFiles(it) }
    val label = stringResource(R.string.add_attachment)
    Box {
        Box(Modifier.testTag("fd.question.attach").size(44.dp).pressable({ open = true }, enabled = enabled).semantics { contentDescription = label }, Alignment.Center) {
            Box(Modifier.size(36.dp).background(c.groupedCard, CircleShape), Alignment.Center) { Symbol(Sym.Add, 15, tint = if (enabled) c.fg else c.muted) }
        }
        DropdownMenu(open, { open = false }, containerColor = c.popover) {
            DropdownMenuItem(
                { Text(stringResource(R.string.photo_library), style = Type.dynamic(16), color = c.fg) },
                { open = false; photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) }, leadingIcon = { Symbol(Sym.Photo, 16, tint = c.fg) },
            )
            DropdownMenuItem(
                { Text(stringResource(R.string.choose_files), style = Type.dynamic(16), color = c.fg) }, { open = false; documents.launch(arrayOf("*/*")) },
                leadingIcon = { Symbol(Sym.Folder, 16, tint = c.fg) },
            )
        }
    }
}

@Composable
private fun FileChip(file: TurnAttachment, enabled: Boolean, onRemove: () -> Unit) {
    val c = Fondation.colors
    Row(Modifier.background(c.groupedCard, CircleShape).padding(start = 10.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        Symbol(if (file.mime.startsWith("image/")) Sym.Photo else Sym.File, 12, tint = c.fg)
        Text(file.filename, Modifier.widthIn(max = 200.dp), style = Type.scaled(13, FontWeight.Normal), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
        SymbolButton(Sym.Close, stringResource(R.string.remove_named, file.filename), onRemove, size = 10, box = 30, tint = c.fg, enabled = enabled)
    }
}
