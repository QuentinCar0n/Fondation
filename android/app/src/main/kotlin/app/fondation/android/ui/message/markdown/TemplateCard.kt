package app.fondation.android.ui.message.markdown

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.MarkdownTemplate

private fun templateSymbol(name: String): Sym = when (name) {
    "rectangle.on.rectangle" -> Sym.Slides
    "number" -> Sym.Tag
    else -> Sym.ofSf(name) ?: Sym.FileText
}

/** An artifact template the agent offers: "Use template" writes its prompt in the composer. */
@Composable
internal fun TemplateCard(template: MarkdownTemplate) {
    val c = Fondation.colors
    val host = LocalMessageHost.current
    val ink = MessageColors.current.ink
    val shape = RoundedCornerShape(12.dp)
    val tile = RoundedCornerShape(8.dp)
    val label = stringResource(R.string.template_named, template.displayName)
    val use = stringResource(R.string.use_named_template, template.displayName)
    Row(
        Modifier.fillMaxWidth().background(c.panel.card.copy(alpha = 0.6f), shape).border(1.dp, c.panel.hairline, shape).padding(horizontal = 12.dp, vertical = 10.dp)
            .semantics { contentDescription = label },
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.size(36.dp).background(ink.copy(alpha = 0.03f), tile).border(1.dp, c.panel.hairline, tile), Alignment.Center) { Symbol(templateSymbol(template.symbol), 16, tint = c.muted) }
        Column(Modifier.weight(1f), Arrangement.spacedBy(1.dp)) {
            Text(template.displayName, style = Type.scaled(13, FontWeight.Medium), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(template.kindLabel, style = Type.scaled(11.5f), color = c.muted)
        }
        host.useTemplate?.let { useTemplate ->
            CapsuleButton(stringResource(R.string.use_template), { useTemplate(template.prompt) }, Modifier.semantics { contentDescription = use }, ButtonKind.Secondary, size = 13, horizontal = 12, vertical = 6)
        }
    }
}
