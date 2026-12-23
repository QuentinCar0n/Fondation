package app.fondation.android.ui.message.markdown

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.thread.feed.ThreadKeys
import kotlinx.coroutines.delay

@Composable
private fun codeText(style: MessageStyle, points: Float = style.codeSize): TextStyle =
    TextStyle(fontSize = style.units(points), lineHeight = 1.3.em, fontFamily = style.mono, color = MessageColors.current.text)

/** The box of a piece of code: a header line, then the content. */
@Composable
internal fun CodeBox(radius: Dp, modifier: Modifier = Modifier, header: @Composable RowScope.() -> Unit, content: @Composable () -> Unit) {
    val colors = MessageColors.current
    val shape = RoundedCornerShape(radius)
    Column(modifier.fillMaxWidth().clip(shape).background(colors.codeBox).border(1.dp, colors.ink.copy(alpha = 0.1f), shape)) {
        Row(Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, top = 7.dp, bottom = 2.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) { header() }
        content()
    }
}

/** Symbol of a header line: 11 points in a target of 44 dp that takes no room. */
@Composable
internal fun HeaderButton(symbol: Sym, label: String, tint: Color = Fondation.colors.muted, onClick: () -> Unit) {
    Box(Modifier.size(16.dp), Alignment.Center) {
        Box(
            Modifier.requiredSize(HeaderTarget).clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClick = onClick).semantics { contentDescription = label },
            Alignment.Center,
        ) { Symbol(symbol, 12, tint = tint) }
    }
}

/** "Copy": the check stands for 1.2 s, no toast. */
@Composable
internal fun CopyButton(text: String, label: String, feedback: Boolean = true) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1_200); copied = false } }
    HeaderButton(if (copied) Sym.Check else Sym.Copy, label, if (copied) MessageColors.done else Fondation.colors.muted) {
        clipboard.setText(AnnotatedString(text)); copied = feedback
    }
}

@Composable
internal fun LanguageLabel(text: String, modifier: Modifier = Modifier) =
    Text(text, modifier, style = Type.scaled(10.5f, design = FontDesign.Monospaced), color = Fondation.colors.muted, maxLines = 1)

@Composable
fun CodeBlock(language: String, code: String, style: MessageStyle, modifier: Modifier = Modifier, extra: (@Composable () -> Unit)? = null) {
    val byDefault = rememberSetting { bool(ThreadKeys.WORD_WRAP) }
    var wrap by rememberSaveable(byDefault) { mutableStateOf(byDefault) }
    CodeBox(
        12.dp, modifier,
        header = {
            LanguageLabel(language.ifBlank { stringResource(R.string.code_text) }, Modifier.weight(1f))
            extra?.invoke()
            HeaderButton(if (wrap) Sym.AlignLeft else Sym.WrapLines, stringResource(if (wrap) R.string.disable_line_wrap else R.string.wrap_lines)) { wrap = !wrap }
            CopyButton(code, stringResource(R.string.copy_code))
        },
    ) {
        SelectionContainer {
            BasicText(
                code, (if (wrap) Modifier.fillMaxWidth() else Modifier.horizontalScroll(rememberScrollState())).padding(start = 12.dp, end = 12.dp, top = 4.dp, bottom = 12.dp),
                style = codeText(style), softWrap = wrap,
            )
        }
    }
}

/** ```` ```markdown ````: the source, and its rendering behind the eye. */
@Composable
internal fun MarkdownFence(language: String, code: String, style: MessageStyle) {
    var rendered by rememberSaveable { mutableStateOf(false) }
    val toggle: @Composable () -> Unit = {
        HeaderButton(if (rendered) Sym.Code else Sym.Eye, stringResource(if (rendered) R.string.show_markdown_source else R.string.show_rendered_markdown)) { rendered = !rendered }
    }
    if (!rendered) CodeBlock(language, code, style, extra = toggle)
    else Box(Modifier.fillMaxWidth().border(1.dp, MessageColors.current.ink.copy(alpha = 0.1f), RoundedCornerShape(8.dp))) {
        MarkdownText(code, Modifier.padding(start = 12.dp, end = 12.dp, bottom = 12.dp, top = 26.dp), style)
        Box(Modifier.align(Alignment.TopEnd).padding(top = 7.dp, end = 12.dp)) { toggle() }
    }
}

@Composable
internal fun PlainCode(code: String, style: MessageStyle) {
    SelectionContainer {
        BasicText(code, Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 8.dp), style = codeText(style, style.size - 1.5f), softWrap = false)
    }
}
