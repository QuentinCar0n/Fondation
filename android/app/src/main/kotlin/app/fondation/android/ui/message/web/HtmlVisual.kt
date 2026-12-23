package app.fondation.android.ui.message.web

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type

/** A visual the agent drew as a page. It is loaded a second time when it fails, then says so. */
@Composable
fun HtmlVisual(title: String, html: String, height: Dp) {
    val c = Fondation.colors
    var attempt by remember(html) { mutableIntStateOf(0) }
    var failed by remember(html) { mutableStateOf(false) }
    var fullScreen by rememberSaveable { mutableStateOf(false) }
    val unavailable = failed || html.isEmpty()
    Column(Modifier.fillMaxWidth().padding(bottom = 8.dp)) {
        Box(Modifier.fillMaxWidth().height(32.dp), Alignment.TopEnd) {
            val open = stringResource(R.string.open_named, title)
            if (!unavailable) Box(
                Modifier.size(28.dp).pressable({ fullScreen = true }).background(c.chip.copy(alpha = 0.8f), CircleShape).border(1.dp, c.border.copy(alpha = 0.6f), CircleShape).semantics { contentDescription = open },
                Alignment.Center,
            ) { Symbol(Sym.Maximize, 12, tint = c.muted) }
        }
        Box(Modifier.fillMaxWidth().height(height), Alignment.Center) {
            if (unavailable) {
                val reload = stringResource(R.string.reload_named, title)
                Box(Modifier.fillMaxSize().pressable({ failed = false; attempt = 0 }).semantics { contentDescription = reload }, Alignment.Center) {
                    Text(stringResource(R.string.page_unavailable), style = Type.scaled(14), color = c.muted)
                }
            } else key(attempt) {
                PageView(html, Modifier.fillMaxSize().semantics { contentDescription = title }) { if (attempt == 0) attempt = 1 else failed = true }
            }
        }
    }
    if (fullScreen) FullScreenCover({ fullScreen = false }) {
        Column(Modifier.fillMaxSize().safeDrawingPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
                Text(title, Modifier.weight(1f), style = Type.scaled(15, FontWeight.SemiBold), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                SymbolButton(Sym.Restore, stringResource(R.string.exit_full_screen), { fullScreen = false }, size = 14, box = 44, tint = c.fg)
            }
            HorizontalDivider(color = c.border)
            PageView(html, Modifier.fillMaxSize()) {}
        }
    }
}
