package app.fondation.android.ui.components

import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticMoment
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import androidx.compose.ui.graphics.Color

/** Material switch in the accent. Pass null as [onChange] inside a row that toggles as a whole. */
@Composable
fun FondationSwitch(checked: Boolean, onChange: ((Boolean) -> Unit)?, modifier: Modifier = Modifier, enabled: Boolean = true) {
    val c = Fondation.colors
    Switch(
        checked, onChange, modifier, enabled = enabled,
        colors = SwitchDefaults.colors(
            checkedThumbColor = c.onPrimary, checkedTrackColor = c.primary, checkedBorderColor = c.primary,
            uncheckedThumbColor = c.muted, uncheckedTrackColor = c.chipStrong, uncheckedBorderColor = c.control,
        ),
    )
}

/**
 * Segmented control: a glass capsule, the chosen segment slides. The choice gives the select
 * haptic. [label] names the group for TalkBack.
 */
@Composable
fun <T> Segments(
    options: List<Pair<T, String>>,
    selected: T,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
    label: String? = null,
    size: Number = 15,
    height: Number = 40,
) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    BoxWithConstraints(
        modifier.fillMaxWidth().glass(CircleShape).padding(4.dp).height(height.toFloat().dp)
            .semantics { label?.let { contentDescription = it } },
    ) {
        val width = maxWidth / options.size
        val index = options.indexOfFirst { it.first == selected }.coerceAtLeast(0)
        val x by animateDpAsState(width * index, LocalMotion.current.spring(), label = "segment")
        Box(Modifier.offset(x = x).width(width).fillMaxHeight().background(c.overlay.copy(alpha = 0.1f), CircleShape))
        Row(Modifier.fillMaxWidth()) {
            options.forEach { (value, text) ->
                val on = value == selected
                Box(
                    Modifier.weight(1f).fillMaxHeight()
                        .pressable({ if (!on) { haptics.play(HapticMoment.SwitchChoice); onSelect(value) } }, role = Role.Tab)
                        .semantics { this.selected = on },
                    Alignment.Center,
                ) {
                    Text(
                        text, Modifier.padding(horizontal = 4.dp), maxLines = 1, overflow = TextOverflow.Ellipsis,
                        style = Type.scaled(size, if (on) FontWeight.SemiBold else FontWeight.Medium),
                        color = if (on) c.fg else c.muted,
                    )
                }
            }
        }
    }
}

/** Search field in a glass capsule: at the bottom of a page, or in a header. */
@Composable
fun SearchField(
    query: String,
    onQuery: (String) -> Unit,
    placeholder: String,
    modifier: Modifier = Modifier,
    minHeight: Number = 48,
    focus: FocusRequester? = null,
    onSearch: () -> Unit = {},
) {
    val c = Fondation.colors
    val style = Type.scaled(17)
    Row(
        modifier.fillMaxWidth().glass(CircleShape).heightIn(min = minHeight.toFloat().dp).padding(start = 16.dp, end = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        Symbol(Sym.Search, 17, tint = c.muted)
        PlainTextField(
            query, onQuery, placeholder, Modifier.weight(1f).then(focus?.let { Modifier.focusRequester(it) } ?: Modifier),
            style = style, action = ImeAction.Search, onAction = onSearch,
        )
        if (query.isNotEmpty()) {
            SymbolButton(Sym.ClearField, stringResource(R.string.clear_search), { onQuery("") }, size = 17, tint = c.fg.copy(alpha = 0.6f))
        }
    }
}

/** One line of text without a frame, for the fields drawn by their container. */
@Composable
fun PlainTextField(
    value: String,
    onValue: (String) -> Unit,
    placeholder: String,
    modifier: Modifier = Modifier,
    style: androidx.compose.ui.text.TextStyle = Type.scaled(16),
    action: ImeAction = ImeAction.Default,
    onAction: () -> Unit = {},
    label: String = placeholder,
) {
    val c = Fondation.colors
    BasicTextField(
        value, onValue,
        modifier.semantics { contentDescription = label },
        textStyle = style.copy(color = c.fg), singleLine = true, cursorBrush = SolidColor(c.primary),
        keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = action),
        keyboardActions = KeyboardActions { onAction() },
        decorationBox = { field ->
            Box(contentAlignment = if (style.textAlign == androidx.compose.ui.text.style.TextAlign.Center) Alignment.Center else Alignment.CenterStart) {
                if (value.isEmpty()) Text(placeholder, style = style, color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                field()
            }
        },
    )
}

/** Turning arc of a wait in a button or a card. */
@Composable
fun Spinner(modifier: Modifier = Modifier, size: Number = 20, color: Color = Fondation.colors.muted) {
    androidx.compose.material3.CircularProgressIndicator(
        modifier.size(size.toFloat().dp), color = color, strokeWidth = (size.toFloat() / 9).dp, trackColor = Color.Transparent,
    )
}

/** Field of a form: its label above, a filled box. */
@Composable
fun FormField(
    value: String,
    onValue: (String) -> Unit,
    label: String,
    modifier: Modifier = Modifier,
    placeholder: String? = null,
    enabled: Boolean = true,
    singleLine: Boolean = true,
    error: String? = null,
    keyboard: KeyboardOptions = KeyboardOptions.Default,
) {
    val c = Fondation.colors
    androidx.compose.material3.OutlinedTextField(
        value, onValue, modifier.fillMaxWidth(), enabled = enabled, singleLine = singleLine, isError = error != null,
        label = { Text(label) }, placeholder = placeholder?.let { { Text(it) } }, supportingText = error?.let { { Text(it) } },
        textStyle = Type.dynamic(16), keyboardOptions = keyboard, shape = androidx.compose.foundation.shape.RoundedCornerShape(12.dp),
        colors = androidx.compose.material3.OutlinedTextFieldDefaults.colors(
            focusedContainerColor = c.panel.field, unfocusedContainerColor = c.panel.field, disabledContainerColor = c.panel.field,
            focusedBorderColor = c.primary, unfocusedBorderColor = c.control, unfocusedLabelColor = c.muted, unfocusedPlaceholderColor = c.tertiary,
            focusedPlaceholderColor = c.tertiary,
        ),
    )
}
