package app.fondation.android.ui.attachments

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.MediaLoader
import app.fondation.android.data.Picture
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.media.shareFiles
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ComposerContextRecord
import uniffi.fondation_client_core.ComposerContextReference
import uniffi.fondation_client_core.composerContextInfo

/** What the sheet of a context can do. Null: not offered. */
class ContextActions(val online: Boolean, val media: MediaLoader?, val openThread: ((String) -> Unit)? = null, val openFile: ((String) -> Unit)? = null, val remove: (() -> Unit)? = null, val openPicture: ((ComposerContextRecord) -> Unit)? = null, val skillPath: (String) -> String? = { null })

@Composable
fun ContextSheet(ref: ComposerContextReference, does: ContextActions, onClose: () -> Unit) {
    val c = Fondation.colors
    val r = ref.record
    val info = remember(r) { r?.let { composerContextInfo(it) } }
    val uri = LocalUriHandler.current
    var offline by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth()) {
        SheetHeader(r?.let { if (it.kind == "terminal") it.terminalLabel else null } ?: info?.label ?: stringResource(R.string.title_context), leading = { Box(Modifier) }, trailing = { SymbolButton(Sym.Close, stringResource(R.string.close), onClose, size = 16, box = 40, tint = c.fg) })
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(start = 20.dp, end = 20.dp, top = 12.dp, bottom = 24.dp).navigationBarsPadding(), Arrangement.spacedBy(16.dp)) {
            when {
                r == null -> Text(stringResource(R.string.context_no_payload), style = Type.dynamic(17), color = c.fg)
                info?.unsupported == true -> Text(stringResource(R.string.context_unsupported), style = Type.dynamic(17), color = c.fg)
                else -> {
                    if (r.kind == "terminal" && r.lineStart != null && r.lineEnd != null) Text(stringResource(R.string.context_lines, r.lineStart!!, r.lineEnd!!), style = Type.scaled(14), color = c.muted)
                    if (r.unavailable == true) Text(stringResource(R.string.context_reference_unavailable), style = Type.scaled(14), color = c.warning)
                    Fields(r, does, onClose)
                }
            }
            if (r != null && info?.isAttachment == true) AttachmentPart(r, does)
            val pull = r?.prUrl?.takeIf { r.kind == "review-comment" && it.lowercase().startsWith("http") }
            if (pull != null) Text(
                stringResource(R.string.open_pull_request), Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).pressable({ if (does.online) runCatching { uri.openUri(pull) }.onFailure { offline = true } else offline = true }).background(c.card).padding(16.dp),
                style = Type.dynamic(17), color = c.fg,
            )
            does.remove?.let { Secondary(stringResource(R.string.remove_from_draft)) { it(); onClose() } }
        }
    }
    if (offline) InfoAlert(stringResource(R.string.pull_request_not_opened), stringResource(R.string.try_when_connected)) { offline = false }
}

@Composable
private fun Fields(r: ComposerContextRecord, does: ContextActions, onClose: () -> Unit) {
    when (r.kind) {
        "terminal" -> Box(Modifier.fillMaxWidth().background(Color.Black, RoundedCornerShape(12.dp)).horizontalScroll(rememberScrollState()).padding(12.dp)) {
            SelectionContainer { Text(r.text.orEmpty(), style = Type.scaled(13, design = FontDesign.Monospaced), color = Color(0xFFEBEBEB), softWrap = false) }
        }
        "review-comment" -> {
            r.prNumber?.let { n -> Field("#$n · ${if (r.prIsDraft == true) "draft" else (r.prState ?: "open").lowercase()}", "${r.prTitle.orEmpty()}\n${r.prHead.orEmpty()} → ${r.prBase.orEmpty()}") }
            Field(stringResource(R.string.field_path), r.path, true); Field(stringResource(R.string.field_comment), r.comment); Field(stringResource(R.string.field_code), r.text, true)
        }
        "preview-annotation" -> {
            Field(stringResource(R.string.field_page), r.pageTitle ?: r.pageUrl); Field("URL", r.pageUrl); Field(stringResource(R.string.field_comment), r.comment)
            Field(stringResource(R.string.field_selection), r.targetSummary); Field(stringResource(R.string.field_changes), r.styleChanges?.joinToString("\n")); ElementFields(r)
        }
        "element" -> { Field(stringResource(R.string.field_page), r.pageUrl); ElementFields(r) }
        "image", "file" -> Field(stringResource(R.string.field_file), listOfNotNull(r.mimeType, r.sizeBytes?.let { fileSize(it) }).joinToString(" · "))
        "mention" -> Field(stringResource(R.string.field_path), r.path, true)
        "thread" -> {
            Field(stringResource(R.string.field_thread), r.title)
            val id = r.threadId
            if (does.openThread != null && id != null && r.unavailable != true) Secondary(stringResource(R.string.open_thread)) { onClose(); does.openThread.invoke(id) }
        }
        "environment" -> Field(stringResource(R.string.machine), r.label)
        "skill" -> {
            Field(stringResource(R.string.field_skill), r.name); Field(stringResource(R.string.field_description), r.skillDescription ?: stringResource(R.string.no_skill_description))
            val path = r.name?.let(does.skillPath)
            if (path != null && does.openFile != null) Secondary(stringResource(R.string.view_instructions)) { onClose(); does.openFile.invoke(path) }
        }
    }
}

@Composable
private fun ElementFields(r: ComposerContextRecord) {
    Field(stringResource(R.string.field_element), r.elementName); Field(stringResource(R.string.field_selector), r.selector, true); Field(stringResource(R.string.field_source), r.sourceLocation, true)
    Field("HTML", r.htmlPreview, true); Field(stringResource(R.string.field_styles), r.styles, true)
}

@Composable
private fun Field(label: String, value: String?, code: Boolean = false) {
    if (value.isNullOrBlank()) return
    val c = Fondation.colors
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(label, style = Type.scaled(12), color = c.muted)
        SelectionContainer { Text(value, style = if (code) Type.dynamic(14, design = FontDesign.Monospaced) else Type.dynamic(16), color = c.fg) }
    }
}

@Composable
internal fun Secondary(text: String, enabled: Boolean = true, busy: Boolean = false, onClick: () -> Unit) {
    val c = Fondation.colors
    Box(Modifier.fillMaxWidth().heightIn(min = 44.dp).alpha(if (enabled) 1f else 0.6f).clip(RoundedCornerShape(12.dp)).pressable(onClick, enabled = enabled).background(c.groupedCard), Alignment.Center) {
        androidx.compose.foundation.layout.Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            if (busy) Spinner(size = 16)
            Text(text, style = Type.scaled(15, FontWeight.Medium), color = c.fg)
        }
    }
}

@Composable
private fun AttachmentPart(r: ComposerContextRecord, does: ContextActions) {
    val c = Fondation.colors
    val hash = r.attachmentHash ?: return
    val name = r.name ?: "attachment"
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val image = r.kind == "image"
    val picture by produceState<Result<Picture>?>(null, hash) { if (image) value = runCatching { requireNotNull(does.media).assetPicture(hash, 1200) } }
    picture?.onSuccess { p ->
        val label = stringResource(R.string.preview_named, name)
        Image(p.image, null, Modifier.fillMaxWidth().heightIn(max = 280.dp).clip(RoundedCornerShape(12.dp)).pressable({ does.openPicture?.invoke(r) }).semantics { contentDescription = label }, contentScale = ContentScale.Fit)
    }?.onFailure { Text(stringResource(if (r.unavailable == true) R.string.local_file_unavailable else R.string.context_file_unavailable), style = Type.scaled(14), color = c.muted) }
    Secondary(stringResource(if (busy) R.string.opening_attachment else R.string.open_or_share), !busy, busy) {
        busy = true
        scope.launch {
            runCatching { shareFiles(context, listOf(namedCopy(context, requireNotNull(does.media).asset(hash), name))) }.onFailure { failed = true }
            busy = false
        }
    }
    if (failed) InfoAlert(stringResource(R.string.attachment_not_opened), stringResource(R.string.reconnect_try_again)) { failed = false }
}
