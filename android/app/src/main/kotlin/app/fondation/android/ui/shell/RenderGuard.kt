package app.fondation.android.ui.shell

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.ButtonKind
import app.fondation.android.ui.components.CapsuleButton
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type

/**
 * Zones that could not be shown, with the text for a bug report. Compose cannot catch the failure
 * of a composition, so a screen that meets data it cannot draw reports it here.
 */
object RenderFailures {
    internal val zones = mutableStateMapOf<String, String>()
    fun report(zone: String, details: String) { zones[zone] = details }
    fun clear(zone: String) { zones.remove(zone) }
}

/** Shows [content], or the failure reported for its zone. */
@Composable
fun RenderGuard(zone: String, title: String, exit: String? = null, onExit: () -> Unit = {}, content: @Composable () -> Unit) {
    val details = RenderFailures.zones[zone]
    if (details == null) content() else RenderFailure(title, details, { RenderFailures.clear(zone) }, exit, onExit)
}

@Composable
fun RenderFailure(title: String, details: String, onRetry: () -> Unit, exit: String? = null, onExit: () -> Unit = {}) {
    val c = Fondation.colors
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var copied by remember { mutableStateOf(false) }
    Box(Modifier.fillMaxSize().background(c.screen), Alignment.Center) {
        Column(
            Modifier.widthIn(max = 420.dp).verticalScroll(rememberScrollState()).padding(28.dp),
            Arrangement.spacedBy(14.dp), Alignment.CenterHorizontally,
        ) {
            Symbol(Sym.Warning, 30, tint = c.warning)
            Text(title, Modifier.semantics { heading() }, style = Type.scaled(20, FontWeight.Bold), color = c.fg, textAlign = TextAlign.Center)
            Text(stringResource(R.string.render_failure_detail), style = Type.scaled(15), color = c.muted, textAlign = TextAlign.Center)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                CapsuleButton(stringResource(R.string.try_again), onRetry, size = 15, horizontal = 18, vertical = 11)
                CapsuleButton(
                    stringResource(if (copied) R.string.copied else R.string.copy_details), { clipboard.setText(AnnotatedString(details)); copied = true },
                    kind = ButtonKind.Secondary, size = 15, horizontal = 18, vertical = 11,
                )
            }
            exit?.let { LinkButton(it, onExit) }
        }
    }
}
