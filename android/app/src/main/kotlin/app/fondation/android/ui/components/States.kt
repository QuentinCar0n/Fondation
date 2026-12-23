package app.fondation.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rgb
import kotlinx.coroutines.delay
import uniffi.fondation_client_core.colorBestOn
import uniffi.fondation_client_core.colorControlFill
import uniffi.fondation_client_core.colorPageBackground
import uniffi.fondation_client_core.colorReadableOn
import androidx.compose.ui.graphics.toArgb

/** Empty screen or list: symbol, title, text, one action. */
@Composable
fun EmptyState(
    title: String,
    modifier: Modifier = Modifier,
    symbol: Sym? = null,
    message: String? = null,
    action: String? = null,
    actionSymbol: Sym? = null,
    maxWidth: Dp = 360.dp,
    onAction: () -> Unit = {},
) {
    val c = Fondation.colors
    Box(modifier.fillMaxSize().padding(horizontal = 40.dp), Alignment.Center) {
        // Scrolls when a large text size makes it taller than the screen.
        Column(
            Modifier.widthIn(max = maxWidth).verticalScroll(rememberScrollState()).padding(vertical = 24.dp),
            Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally,
        ) {
            symbol?.let { Symbol(it, 34, tint = c.tertiary) }
            Text(title, Modifier.semantics { heading() }, style = Type.scaled(20, FontWeight.Bold), color = c.fg, textAlign = TextAlign.Center)
            message?.let { Text(it, style = Type.scaled(16), color = c.muted, textAlign = TextAlign.Center) }
            action?.let {
                CapsuleButton(it, onAction, Modifier.padding(top = 6.dp), symbol = actionSymbol, vertical = if (actionSymbol == null) 12 else 14)
            }
        }
    }
}

/** Placeholder card of a list that loads ("Loading environments"). */
@Composable
fun LoadingCard(title: String, detail: String, modifier: Modifier = Modifier) {
    val c = Fondation.colors
    Column(
        modifier.fillMaxWidth().background(c.groupedCard, androidx.compose.foundation.shape.RoundedCornerShape(28.dp))
            .padding(vertical = 28.dp, horizontal = 24.dp),
        Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally,
    ) {
        Spinner(Modifier.padding(bottom = 4.dp))
        Text(title, style = Type.scaled(18, FontWeight.Bold), color = c.fg, textAlign = TextAlign.Center)
        Text(detail, style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
    }
}

/**
 * Error in a page (`FErrorBlock`): title, one line of cause, Retry, and the raw text on demand
 * with Copy. The texts come from the core (`describeError`).
 */
@Composable
fun ErrorBlock(title: String, modifier: Modifier = Modifier, cause: String? = null, details: String? = null, onRetry: (() -> Unit)? = null) {
    val c = Fondation.colors
    var open by rememberSaveable { mutableStateOf(false) }
    Row(modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp)) {
        Symbol(Sym.WarningFilled, 13, Modifier.padding(top = 2.dp), c.danger)
        Column(Modifier.weight(1f), Arrangement.spacedBy(6.dp)) {
            Text(title, style = Type.scaled(15, FontWeight.SemiBold), color = c.fg)
            cause?.let {
                Text(it, style = Type.scaled(15), color = c.muted, maxLines = if (open) Int.MAX_VALUE else 1, overflow = TextOverflow.Ellipsis)
            }
            if (onRetry != null || !details.isNullOrEmpty()) {
                Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
                    onRetry?.let { RetryButton(it) }
                    if (!details.isNullOrEmpty()) DetailsToggle(open) { open = !open }
                }
            }
            if (open && !details.isNullOrEmpty()) DetailsBox(details)
        }
    }
}

/** Retry of an error: its fill stands out from the page whatever the accent. */
@Composable
fun RetryButton(onClick: () -> Unit, modifier: Modifier = Modifier, title: String = stringResource(R.string.retry)) {
    val c = Fondation.colors
    val fill = colorControlFill(c.primary.toRgb(), colorPageBackground(c.dark))
    val spoken = stringResource(R.string.retry_now)
    Box(
        modifier.pressable(onClick, label = spoken).background(rgb(fill), Shapes.capsule).padding(horizontal = 14.dp, vertical = 7.dp),
        Alignment.Center,
    ) { Text(title, style = Type.scaled(14, FontWeight.SemiBold), color = rgb(colorBestOn(fill))) }
}

private fun androidx.compose.ui.graphics.Color.toRgb(): UInt = (toArgb() and 0xFFFFFF).toUInt()

@Composable
private fun DetailsToggle(open: Boolean, onToggle: () -> Unit) {
    val c = Fondation.colors
    val ink = rgb(colorReadableOn(colorPageBackground(c.dark), c.primary.toRgb()))
    val spoken = stringResource(if (open) R.string.hide_details else R.string.show_details)
    Row(
        Modifier.pressable(onToggle, label = spoken).padding(vertical = 10.dp),
        Arrangement.spacedBy(3.dp), Alignment.CenterVertically,
    ) {
        Text(stringResource(R.string.details), style = Type.scaled(14), color = ink)
        Symbol(Sym.Forward, 11, Modifier.rotate(if (open) 90f else 0f), ink)
    }
}

@Composable
private fun DetailsBox(text: String) {
    val c = Fondation.colors
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1_600); copied = false } }
    Column(Modifier.fillMaxWidth().background(c.chip, Shapes.inner).padding(10.dp), Arrangement.spacedBy(6.dp)) {
        SelectionContainer { Text(text, style = Type.scaled(12, design = FontDesign.Monospaced), color = c.muted) }
        LinkButton(stringResource(if (copied) R.string.copied else R.string.copy), { clipboard.setText(AnnotatedString(text)); copied = true }, size = 13)
    }
}
