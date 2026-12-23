package app.fondation.android.ui.thread

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalTextSettings
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import com.mikepenz.markdown.m3.Markdown
import com.mikepenz.markdown.m3.markdownColor
import com.mikepenz.markdown.m3.markdownTypography
import uniffi.fondation_client_core.TimelineItemView

private const val CURSOR = "\u258C"

/** Draws an item with the first registered row that takes it. */
@Composable
fun TimelineRow(item: TimelineItemView, actions: TimelineActions) {
    val row = LocalAreas.current.row(item)
    if (row != null) row.content(item, actions) else PlainRow(item)
}

@Composable
fun UserMessageRow(item: TimelineItemView) {
    val p = Fondation.colors.panel
    Box(Modifier.fillMaxWidth().padding(start = 40.dp), Alignment.CenterEnd) {
        Text(
            item.text, Modifier.background(p.bubble, RoundedCornerShape(20.dp)).padding(horizontal = 14.dp, vertical = 10.dp),
            style = Type.dynamic(17), color = p.textStrong,
        )
    }
}

/** Paragraphs, code and lists through the Markdown library, until the message area draws its own. */
@Composable
fun AssistantMessageRow(item: TimelineItemView) {
    val p = Fondation.colors.panel
    val body = Type.dynamic(17 * LocalTextSettings.current.replyScale)
    // The cursor is appended to the text so it follows the last line.
    Markdown(
        if (item.streaming) item.text + CURSOR else item.text,
        colors = markdownColor(text = p.text, codeBackground = p.code),
        typography = markdownTypography(text = body, paragraph = body, ordered = body, bullet = body, list = body),
        modifier = Modifier.fillMaxWidth(),
    )
}

@Composable
fun ToolRow(item: TimelineItemView) {
    val p = Fondation.colors.panel
    Text(item.text, Modifier.fillMaxWidth().background(p.code, Shapes.inner).padding(10.dp), style = Type.dynamic(13), color = p.textMuted)
}

@Composable
fun PlainRow(item: TimelineItemView) {
    Text(item.text, style = Type.dynamic(13), color = Fondation.colors.panel.textMuted)
}
