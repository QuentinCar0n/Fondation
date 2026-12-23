package app.fondation.android.ui.thread.rows

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.message.markdown.MessageColors
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.FontDesign
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.delay

/** The line that opens and closes a row: the whole width answers, TalkBack says "Expanded" or "Collapsed". */
@Composable
fun Modifier.foldLine(open: Boolean, hint: String? = null, onClick: () -> Unit): Modifier {
    val state = stringResource(if (open) R.string.expanded else R.string.collapsed)
    return clickable(remember { MutableInteractionSource() }, null, onClickLabel = hint, role = Role.Button, onClick = onClick).semantics { stateDescription = state }
}

/** The chevron of a fold: to the right, a quarter turn when open; [down]: down, half a turn. */
@Composable
fun FoldMark(open: Boolean, size: Number, down: Boolean = false, tint: Color = Fondation.colors.panel.textDim) {
    val turn by animateFloatAsState(if (open) (if (down) 180f else 90f) else 0f, LocalMotion.current.snappy(), label = "fold")
    Symbol(if (down) Sym.ExpandDown else Sym.Forward, size, Modifier.rotate(turn), tint)
}

/** Box of a text that opens under a row. */
@Composable
fun DetailBox(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) =
    Column(modifier.fillMaxWidth().background(Fondation.colors.panel.code, RoundedCornerShape(8.dp)).padding(10.dp), Arrangement.spacedBy(6.dp), content = content)

@Composable
fun SelectableDetail(text: String, size: Number = 12, mono: Boolean = false, color: Color = Fondation.colors.muted) =
    SelectionContainer { Text(text, style = Type.dynamic(size, design = if (mono) FontDesign.Monospaced else FontDesign.Default), color = color) }

/** "+3 -1" in the colors of a diff. */
@Composable
fun DiffCounts(added: UInt, removed: UInt, size: Number = 11) = Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
    Text("+$added", style = Type.scaled(size, design = FontDesign.Monospaced), color = app.fondation.android.ui.theme.FixedColors.added)
    Text("-$removed", style = Type.scaled(size, design = FontDesign.Monospaced), color = app.fondation.android.ui.theme.FixedColors.removed)
}

/** Small button with a line around it, for the actions of a row. */
@Composable
fun RowButton(text: String, onClick: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true) {
    val c = Fondation.colors
    Box(modifier.heightIn(min = 44.dp).pressable(onClick, enabled = enabled), Alignment.Center) {
        Text(text, Modifier.background(c.overlay.copy(alpha = 0.08f), RoundedCornerShape(8.dp)).padding(horizontal = 10.dp, vertical = 5.dp), style = Type.scaled(13, FontWeight.Medium), color = c.fg)
    }
}

/** A quiet line of the life of a thread: compaction, fork, interruption. */
@Composable
fun LifecycleLine(symbol: Sym, label: String, detail: String? = null, action: String? = null, onAction: () -> Unit = {}) {
    val c = Fondation.colors
    Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Symbol(symbol, 11, tint = c.muted)
        Text(label, style = Type.scaled(12, FontWeight.Medium), color = c.muted)
        if (!detail.isNullOrEmpty()) Text(detail, Modifier.weight(1f, fill = false), style = Type.scaled(12), color = c.tertiary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        action?.let {
            Box(Modifier.weight(1f), Alignment.CenterEnd) {
                Box(Modifier.heightIn(min = 32.dp).pressable(onAction), Alignment.Center) { Text(it, style = Type.scaled(12, FontWeight.Medium), color = MessageColors.link) }
            }
        }
    }
}

/** The time now, moving every [everyMs]. Null [everyMs]: it stands still. */
@Composable
fun rememberNow(everyMs: Long?): Long {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(everyMs) { while (everyMs != null) { now = System.currentTimeMillis(); delay(everyMs - now % everyMs) } }
    return now
}

/** The name the core gives a symbol by, or [other]. */
fun symbolOf(name: String?, other: Sym): Sym = name?.let(Sym::ofSf) ?: other

/** Card of an agent and of its result. */
@Composable
fun Modifier.agentCard(): Modifier = background(Fondation.colors.panel.fg.copy(alpha = if (Fondation.colors.dark) 0.05f else 0.035f), RoundedCornerShape(14.dp))

@Composable
fun HairlineBox(radius: Dp, modifier: Modifier = Modifier, content: @Composable () -> Unit) =
    Box(modifier.border(1.dp, Fondation.colors.panel.hairline, RoundedCornerShape(radius))) { content() }

@Composable
fun Slot18(content: @Composable () -> Unit) = Box(Modifier.size(18.dp), Alignment.Center) { content() }
