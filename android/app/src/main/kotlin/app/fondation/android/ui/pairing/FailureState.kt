package app.fondation.android.ui.pairing

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.shell.LocalGraph
import app.fondation.android.ui.shell.Navigator
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import kotlinx.coroutines.delay

/**
 * A page that cannot load: no machine yet, or a machine that does not answer. [context] says what
 * is missing, before the help ("Your bots live on your computer.").
 */
@Composable
fun FailureState(navigator: Navigator, onRetry: () -> Unit, modifier: Modifier = Modifier, context: String? = null) {
    val chosen by LocalGraph.current.repository.chosen.collectAsStateWithLifecycle()
    val haptics = rememberHaptics()
    var trying by remember { mutableStateOf(false) }
    LaunchedEffect(trying) { if (trying) { delay(1_500); trying = false } }
    if (chosen == null) FailureColumn(
        Sym.Device, stringResource(R.string.failure_unpaired), stringResource(R.string.failure_unpaired_detail), stringResource(R.string.failure_unpaired_action), modifier,
    ) { navigator.open(Route.Welcome) }
    else FailureColumn(
        Sym.BackupOff, stringResource(R.string.failure_away), listOfNotNull(context, stringResource(R.string.failure_away_detail)).joinToString(" "),
        stringResource(if (trying) R.string.failure_trying else R.string.try_again), modifier, enabled = !trying,
    ) { haptics.play(HapticLevel.Tap); trying = true; onRetry() }
}

@Composable
private fun FailureColumn(symbol: Sym, title: String, help: String, action: String, modifier: Modifier, enabled: Boolean = true, onAction: () -> Unit) {
    val c = Fondation.colors
    Column(modifier.widthIn(max = 420.dp).padding(horizontal = 32.dp, vertical = 40.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
        Box(Modifier.size(56.dp).background(c.fg.copy(alpha = 0.05f), CircleShape), Alignment.Center) { Symbol(symbol, 24, tint = c.muted) }
        Text(title, Modifier.semantics { heading() }, style = Type.scaled(17, FontWeight.SemiBold), color = c.fg, textAlign = TextAlign.Center)
        Text(help, style = Type.scaled(14), color = c.muted, textAlign = TextAlign.Center)
        Box(
            Modifier.padding(top = 4.dp).pressable(onAction, enabled = enabled).background(c.fg.copy(alpha = 0.07f), CircleShape).heightIn(min = 44.dp).padding(horizontal = 20.dp),
            Alignment.Center,
        ) { Text(action, style = Type.scaled(15, FontWeight.SemiBold), color = c.fg) }
    }
}
