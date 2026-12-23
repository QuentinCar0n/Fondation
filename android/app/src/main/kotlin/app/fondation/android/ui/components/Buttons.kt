package app.fondation.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.fondation.android.R
import androidx.compose.ui.res.stringResource
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FixedColors
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular

enum class ButtonKind {
    /** Accent fill. The main action of a screen or a card. */
    Primary,
    /** Raised chip. The other action beside it. */
    Secondary,
    /** Accent text without a fill. */
    Link,
    /** Red text on a soft red fill. */
    Destructive,
}

/**
 * Capsule button of the app. The label of a primary button is white, as in the Apple code, unless
 * [readable] asks for the ink or white that reads best on the accent (approval cards, forms).
 */
@Composable
fun CapsuleButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    kind: ButtonKind = ButtonKind.Primary,
    symbol: Sym? = null,
    size: Number = 16,
    horizontal: Number = 20,
    vertical: Number = 12,
    enabled: Boolean = true,
    busy: Boolean = false,
    readable: Boolean = false,
) {
    val c = Fondation.colors
    val label = when (kind) {
        ButtonKind.Primary -> if (readable) c.onPrimary else Color.White
        ButtonKind.Secondary -> c.fg
        ButtonKind.Link -> c.primary
        ButtonKind.Destructive -> c.danger
    }
    val fill = when (kind) {
        ButtonKind.Primary -> c.primary
        ButtonKind.Secondary -> c.chip
        ButtonKind.Link -> Color.Transparent
        ButtonKind.Destructive -> c.dangerSoft
    }
    val weight = if (kind == ButtonKind.Primary) FontWeight.Bold else FontWeight.SemiBold
    Row(
        modifier
            .minimumInteractiveComponentSize()
            .alpha(if (enabled) 1f else 0.5f)
            .pressable(onClick, enabled = enabled && !busy)
            .background(fill, CircleShape)
            .padding(horizontal = horizontal.toFloat().dp, vertical = vertical.toFloat().dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (busy) CircularProgressIndicator(Modifier.size(16.dp), color = label, strokeWidth = 2.dp)
        else symbol?.let { Symbol(it, size, tint = label) }
        Text(text, style = Type.scaled(size, weight), color = label, textAlign = TextAlign.Center)
    }
}

/** Text button in the accent, at least 44 dp high ("Try again", "Show All"). */
@Composable
fun LinkButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    size: Number = 15,
    weight: FontWeight = FontWeight.SemiBold,
    color: Color = Fondation.colors.primary,
    enabled: Boolean = true,
) {
    Box(
        modifier.heightIn(min = Dimens.target).alpha(if (enabled) 1f else 0.5f).pressable(onClick, enabled = enabled),
        contentAlignment = Alignment.Center,
    ) { Text(text, style = Type.scaled(size, weight), color = color) }
}

/**
 * Round button of the headers: the symbol in a true circle of 44 dp. [selected] shows the accent.
 * [nudge] moves a symbol whose mass is off its center (the pencil of New chat).
 */
@Composable
fun RoundBarButton(
    symbol: Sym,
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    size: Number = 17,
    nudge: DpOffset = DpOffset.Zero,
    selected: Boolean = false,
    state: String? = null,
    enabled: Boolean = true,
) {
    val c = Fondation.colors
    Box(
        modifier
            .size(Dimens.roundButton)
            .alpha(if (enabled) 1f else 0.5f)
            .pressable(onClick, enabled = enabled)
            .glass(CircleShape)
            .semantics {
                contentDescription = label
                if (selected) this.selected = true
                state?.let { stateDescription = it }
            },
        contentAlignment = Alignment.Center,
    ) { Symbol(symbol, size, Modifier.offset(nudge.x, nudge.y), if (selected) c.primary else c.fg) }
}

@Composable
fun NewChatButton(onClick: () -> Unit, modifier: Modifier = Modifier) = RoundBarButton(
    Sym.NewChat, stringResource(R.string.new_chat), onClick, modifier, size = 16, nudge = DpOffset(1.dp, (-1).dp),
)

/** The bell of the headers, with the count of what waits for the user. */
@Composable
fun NotificationsButton(waiting: Int, onClick: () -> Unit, modifier: Modifier = Modifier) {
    Box(modifier) {
        RoundBarButton(
            Sym.Notifications, stringResource(R.string.notifications), onClick,
            state = if (waiting > 0) stringResource(R.string.notifications_waiting, waiting) else null,
        )
        if (waiting > 0) {
            Text(
                "${minOf(waiting, 99)}",
                Modifier.align(Alignment.TopEnd).offset(2.dp, (-2).dp).clearAndSetSemantics {}
                    .background(FixedColors.badge, CircleShape)
                    .defaultMinSize(16.dp, 16.dp).padding(horizontal = 4.dp, vertical = 1.dp).widthIn(min = 8.dp),
                style = Type.scaled(10, FontWeight.Bold).tabular().copy(lineHeight = 14.sp),
                color = Color.White, textAlign = TextAlign.Center,
            )
        }
    }
}

/** Symbol button without a fill, for the inside of rows and panel headers. */
@Composable
fun SymbolButton(
    symbol: Sym,
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    size: Number = 16,
    box: Number = 32,
    tint: Color = Fondation.colors.panel.fgMuted,
    active: Boolean = false,
    enabled: Boolean = true,
) {
    val c = Fondation.colors
    Box(
        modifier
            .minimumInteractiveComponentSize()
            .size(box.toFloat().dp)
            .alpha(if (enabled) 1f else 0.5f)
            .pressable(onClick, enabled = enabled)
            .then(if (active) Modifier.background(c.panel.pill, app.fondation.android.ui.theme.Shapes.chip) else Modifier)
            .semantics { contentDescription = label; if (active) selected = true },
        contentAlignment = Alignment.Center,
    ) { Symbol(symbol, size, tint = if (active) c.panel.fg else tint) }
}
