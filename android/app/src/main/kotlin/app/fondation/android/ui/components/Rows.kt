package app.fondation.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Shapes
import app.fondation.android.ui.theme.Type

/** Title of a group of rows, with an optional line under it. */
@Composable
fun GroupHeader(title: String, modifier: Modifier = Modifier, footer: String? = null) {
    val c = Fondation.colors
    Column(modifier.fillMaxWidth().padding(horizontal = Dimens.pagePadding), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(title, Modifier.semantics { heading() }, style = Type.scaled(15, FontWeight.SemiBold), color = c.muted)
        if (!footer.isNullOrEmpty()) Text(footer, style = Type.scaled(14), color = c.tertiary)
    }
}

/** Group of rows with its title above and its footer below. Rows draw their own separators. */
@Composable
fun RowGroup(
    modifier: Modifier = Modifier,
    title: String? = null,
    footer: String? = null,
    rows: List<@Composable () -> Unit>,
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(Dimens.headerGap)) {
        title?.let { GroupHeader(it) }
        GroupedCard {
            rows.forEachIndexed { i, row ->
                if (i > 0) RowSeparator()
                row()
            }
        }
        footer?.let {
            Text(it, Modifier.padding(horizontal = Dimens.pagePadding), style = Type.scaled(14), color = Fondation.colors.muted)
        }
    }
}

@Composable
fun RowSeparator(modifier: Modifier = Modifier, inset: Number = 16) {
    HorizontalDivider(modifier.padding(start = inset.toFloat().dp), thickness = 1.dp, color = Fondation.colors.borderSubtle)
}

/**
 * Row of a list: leading picture, title, detail, value, trailing content. With [onClick] the row
 * is one button; [selected] is the open row of a sidebar.
 */
@Composable
fun ListRow(
    title: String,
    modifier: Modifier = Modifier,
    detail: String? = null,
    symbol: Sym? = null,
    leading: (@Composable () -> Unit)? = null,
    value: String? = null,
    chevron: Boolean = false,
    selected: Boolean = false,
    destructive: Boolean = false,
    enabled: Boolean = true,
    onClick: (() -> Unit)? = null,
    trailing: (@Composable RowScope.() -> Unit)? = null,
) {
    val c = Fondation.colors
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    Row(
        modifier
            .fillMaxWidth()
            .then(if (selected) Modifier.padding(horizontal = 8.dp).background(c.selection, Shapes.row) else Modifier)
            .then(if (pressed) Modifier.background(c.overlay.copy(alpha = 0.06f)) else Modifier)
            .then(
                if (onClick != null) Modifier.clickable(source, null, enabled, role = Role.Button, onClick = onClick) else Modifier,
            )
            .semantics(mergeDescendants = true) { if (selected) this.selected = true }
            .alpha(if (enabled) 1f else 0.5f)
            .heightIn(min = Dimens.rowMinHeight)
            .padding(horizontal = if (selected) 8.dp else Dimens.pagePadding, vertical = Dimens.rowPadding),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (leading != null) leading()
        else symbol?.let {
            Box(Modifier.size(28.dp), Alignment.Center) { Symbol(it, 17, tint = if (destructive) c.danger else c.muted) }
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, style = Type.scaled(16), color = if (destructive) c.danger else c.fg)
            detail?.let { Text(it, style = Type.scaled(13), color = c.muted) }
        }
        value?.let {
            Text(it, Modifier.widthIn(max = 160.dp), style = Type.scaled(15), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        trailing?.invoke(this)
        if (chevron) Symbol(Sym.Forward, 14, tint = c.chevron)
    }
}

/** Row with a switch: the whole row toggles, and it reads as one switch. */
@Composable
fun ToggleRow(
    title: String,
    checked: Boolean,
    onChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
    detail: String? = null,
    symbol: Sym? = null,
    enabled: Boolean = true,
) {
    ListRow(
        title,
        modifier.toggleable(checked, enabled = enabled, role = Role.Switch, onValueChange = onChange),
        detail = detail, symbol = symbol, enabled = enabled,
        trailing = { FondationSwitch(checked, null, enabled = enabled) },
    )
}

/** Row of a choice in a group: the chosen one has the check. */
@Composable
fun ChoiceRow(title: String, selected: Boolean, onClick: () -> Unit, modifier: Modifier = Modifier, detail: String? = null) {
    ListRow(
        title, modifier.semantics { this.selected = selected }, detail = detail, onClick = onClick,
        trailing = {
            Box(Modifier.size(22.dp), Alignment.Center) { if (selected) Symbol(Sym.Check, 15, tint = Fondation.colors.primary) }
        },
    )
}

/** Large row of a project (Choose project). */
@Composable
fun ProjectRow(title: String, subtitle: String, onClick: () -> Unit, modifier: Modifier = Modifier, icon: @Composable () -> Unit) {
    val c = Fondation.colors
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    Row(
        modifier.fillMaxWidth().background(if (pressed) c.card else Color.Transparent)
            .clickable(source, null, role = Role.Button, onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 14.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(28.dp), Alignment.Center) { icon() }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
            Text(title, style = Type.scaled(16, FontWeight.Bold), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(subtitle, style = Type.scaled(13), color = c.muted, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
        }
        Symbol(Sym.Forward, 14, tint = c.chevron)
    }
}
