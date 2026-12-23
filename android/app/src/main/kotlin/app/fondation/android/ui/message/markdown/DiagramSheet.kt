package app.fondation.android.ui.message.markdown

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type
import uniffi.fondation_client_core.MermaidDiagram

/** The diagram alone, zoomed by steps of a quarter, from 0.25 to 6. */
@Composable
internal fun DiagramSheet(diagram: MermaidDiagram, onClose: () -> Unit) {
    var zoom by rememberSaveable { mutableFloatStateOf(1f) }
    val c = Fondation.colors
    FondationSheet(onClose) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Text(stringResource(R.string.mermaid_diagram), Modifier.weight(1f).semantics { heading() }, style = Type.scaled(13, FontWeight.SemiBold), color = c.fg)
            SymbolButton(Sym.ZoomOut, stringResource(R.string.zoom_out), { zoom = (zoom / 1.25f).coerceAtLeast(0.25f) }, tint = c.fg)
            SymbolButton(Sym.Undo, stringResource(R.string.reset_zoom), { zoom = 1f }, tint = c.fg)
            SymbolButton(Sym.ZoomIn, stringResource(R.string.zoom_in), { zoom = (zoom * 1.25f).coerceAtMost(6f) }, tint = c.fg)
            SymbolButton(Sym.Close, stringResource(R.string.close), onClose, tint = c.fg)
        }
        HorizontalDivider(color = c.border)
        Box(Modifier.fillMaxSize().horizontalScroll(rememberScrollState()).verticalScroll(rememberScrollState())) { Diagram(diagram, zoom, Modifier.padding(24.dp)) }
    }
}
