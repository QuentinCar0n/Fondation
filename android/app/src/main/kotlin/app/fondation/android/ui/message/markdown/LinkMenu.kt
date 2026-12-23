package app.fondation.android.ui.message.markdown

import android.content.Context
import android.content.Intent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.MarkdownLink
import uniffi.fondation_client_core.MarkdownLinkTarget
import uniffi.fondation_client_core.MarkdownMenuAction
import uniffi.fondation_client_core.markdownLinkMenu

/** The menu of a long press on a link. Its entries and their texts come from the core. */
@Composable
internal fun LinkMenu(link: MarkdownLink, at: Offset, onOpen: (MarkdownLink) -> Unit, onDismiss: () -> Unit) {
    val host = LocalMessageHost.current
    val target = link.target
    val menu = remember(link) { markdownLinkMenu(link, (target as? MarkdownLinkTarget.Thread)?.let { host.threadTitle(it.threadId) }) }
    val copy = rememberCopy()
    val context = LocalContext.current
    val density = LocalDensity.current
    val path = (target as? MarkdownLinkTarget.File)?.path ?: link.url
    fun run(action: MarkdownMenuAction) {
        when (action) {
            MarkdownMenuAction.OPEN, MarkdownMenuAction.OPEN_THREAD, MarkdownMenuAction.OPEN_IN_BROWSER -> onOpen(link)
            MarkdownMenuAction.OPEN_IN_FILE_VIEWER, MarkdownMenuAction.PREVIEW_MEDIA, MarkdownMenuAction.OPEN_DIFF -> host.openFile(path)
            MarkdownMenuAction.VIEW_INSTRUCTIONS -> (target as? MarkdownLinkTarget.Skill)?.instructionsPath?.let(host::openFile)
            MarkdownMenuAction.COPY_RELATIVE_PATH -> copy(host.relativePath(path))
            MarkdownMenuAction.COPY_FULL_PATH -> copy(host.fullPath(path))
            MarkdownMenuAction.COPY_URL -> copy(link.url)
            MarkdownMenuAction.COPY_SKILL -> copy("$" + ((target as? MarkdownLinkTarget.Skill)?.name ?: ""))
            MarkdownMenuAction.COPY_MODEL -> copy((target as? MarkdownLinkTarget.Model)?.source ?: link.url)
            MarkdownMenuAction.SHARE_URL -> shareText(context, link.url)
            MarkdownMenuAction.SHARE_MODEL -> shareText(context, (target as? MarkdownLinkTarget.Model)?.source ?: link.url)
            MarkdownMenuAction.DOWNLOAD, MarkdownMenuAction.SAVE_MEDIA -> host.shareFile(path)
            // Entries of the computer apps.
            MarkdownMenuAction.REVEAL, MarkdownMenuAction.COPY_IMAGE -> Unit
        }
    }
    Box(Modifier.padding(0.dp)) {
        DropdownMenu(
            true, onDismiss, offset = with(density) { DpOffset(at.x.toDp(), at.y.toDp()) }, containerColor = Fondation.colors.popover,
        ) {
            Text(
                menu.title, Modifier.padding(horizontal = 12.dp, vertical = 6.dp).widthIn(max = 280.dp), style = Type.scaled(12, FontWeight.Medium),
                color = Fondation.colors.muted, maxLines = 2, overflow = TextOverflow.MiddleEllipsis,
            )
            menu.items.forEach { entry ->
                DropdownMenuItem(
                    text = { Text(entry.title, style = Type.scaled(16), color = Fondation.colors.fg) }, enabled = entry.enabled,
                    onClick = { onDismiss(); run(entry.action) },
                )
            }
        }
    }
}

/** The share sheet of the system. */
fun shareText(context: Context, text: String) {
    val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
    context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}
