package app.fondation.android.ui.thread.rows

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.InlineTextContent
import androidx.compose.foundation.text.appendInlineContent
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.Placeholder
import androidx.compose.ui.text.PlaceholderVerticalAlign
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.TimelineActions
import app.fondation.android.ui.thread.feed.SkillInfo
import uniffi.fondation_client_core.TimelineSkillMention

/** A message with the skills it names as chips in its lines. */
@Composable
internal fun SkillText(text: String, mentions: List<TimelineSkillMention>, style: TextStyle, limit: Int?, actions: TimelineActions) {
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    val label = Type.scaled(13, FontWeight.Medium)
    val shown = remember(text, mentions) {
        buildAnnotatedString {
            var from = 0
            mentions.forEachIndexed { i, m -> append(text.substring(from, m.start.toInt())); appendInlineContent("$i", "$" + m.name); from = m.end.toInt() }
            append(text.substring(from))
        }
    }
    val chips = mentions.withIndex().associate { (i, m) ->
        val size = remember(m.name, label, density) {
            val word = measurer.measure(m.name, label)
            // The symbol and its gap, then 4 dp at each side.
            with(density) { Placeholder((word.size.width + (16 * fontScale + 11).dp.toPx()).toSp(), (word.size.height + 4.dp.toPx()).toSp(), PlaceholderVerticalAlign.TextCenter) }
        }
        "$i" to InlineTextContent(size) { SkillChip(actions.skills.firstOrNull { it.name == m.name }, m.name, label, actions) }
    }
    BasicText(shown, style = style, inlineContent = chips, maxLines = limit ?: Int.MAX_VALUE, overflow = TextOverflow.Clip)
}

@Composable
private fun SkillChip(skill: SkillInfo?, name: String, label: TextStyle, actions: TimelineActions) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    val spoken = stringResource(R.string.skill_spoken, name)
    Box {
        Row(
            Modifier.fillMaxSize().pressable({ open = true }).background(MessageColors.skill.copy(alpha = 0.12f), RoundedCornerShape(4.dp)).padding(horizontal = 4.dp).semantics { contentDescription = spoken },
            Arrangement.spacedBy(3.dp), Alignment.CenterVertically,
        ) {
            Symbol(Sym.Sparkles, 10, tint = MessageColors.skill)
            Text(name, style = label, color = MessageColors.skill, maxLines = 1, softWrap = false)
        }
        DropdownMenu(open, { open = false }, containerColor = c.popover) {
            Column(Modifier.width(280.dp).padding(10.dp), Arrangement.spacedBy(12.dp)) {
                Text(name, style = label, color = c.fg)
                Text(skill?.description?.trim().orEmpty().ifEmpty { stringResource(R.string.skill_no_description) }, style = Type.scaled(13), color = c.muted)
                skill?.path?.takeIf { it.isNotEmpty() }?.let { path -> RowButton(stringResource(R.string.view_instructions), { open = false; actions.openFile(path) }) }
            }
        }
    }
}
