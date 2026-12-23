package app.fondation.android.ui.thread

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Spinner
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.Radii
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics

/** The message box: a line of extras, the text, then buttons at both ends of the last line. */
@Composable
fun Composer(
    draft: String,
    sending: Boolean,
    running: Boolean,
    onDraft: (String) -> Unit,
    onSend: () -> Unit,
    onStop: () -> Unit,
    modifier: Modifier = Modifier,
    placeholder: String = stringResource(R.string.message),
    canSend: Boolean = true,
    /** Files go with the message: it may have no text. */
    hasFiles: Boolean = false,
    focus: FocusRequester? = null,
    top: @Composable () -> Unit = {},
    leading: @Composable () -> Unit = {},
    trailing: @Composable () -> Unit = {},
) {
    val c = Fondation.colors
    val shape = RoundedCornerShape(Radii.composer)
    val haptics = rememberHaptics()
    Column(
        modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp)
            .background(if (c.dark) c.groupedCard else c.screen, shape).border(1.dp, c.control.copy(alpha = 0.7f), shape).padding(6.dp),
    ) {
        top()
        BasicTextField(
            draft, onDraft,
            Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp).then(focus?.let { Modifier.focusRequester(it) } ?: Modifier)
                .semantics { contentDescription = placeholder },
            textStyle = Type.dynamic(17).copy(color = c.fg), maxLines = 6, cursorBrush = SolidColor(c.primary),
            decorationBox = { field ->
                Box {
                    if (draft.isEmpty()) Text(placeholder, style = Type.dynamic(17), color = c.muted)
                    field()
                }
            },
        )
        Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
            leading()
            Box(Modifier.weight(1f))
            trailing()
            if (running) SendButton(Sym.Stop, stringResource(R.string.stop), c.dangerSoft, c.danger) { haptics.play(HapticMoment.Stop); onStop() }
            else {
                val ready = canSend && (draft.isNotBlank() || hasFiles) && !sending
                SendButton(
                    Sym.Send, stringResource(R.string.send), if (ready || sending) c.panel.sendFill else c.control,
                    if (ready || sending) c.panel.sendGlyph else c.muted, enabled = ready, busy = sending,
                ) { haptics.play(HapticMoment.Send); onSend() }
            }
        }
    }
}

@Composable
private fun SendButton(
    symbol: Sym, label: String, fill: androidx.compose.ui.graphics.Color, ink: androidx.compose.ui.graphics.Color,
    enabled: Boolean = true, busy: Boolean = false, onClick: () -> Unit,
) {
    Box(
        Modifier.minimumInteractiveComponentSize().size(34.dp).pressable(onClick, enabled = enabled).background(fill, CircleShape).semantics { contentDescription = label },
        Alignment.Center,
    ) { if (busy) Spinner(size = 16, color = ink) else Symbol(symbol, 15, tint = ink) }
}
