package app.fondation.android.ui.composer

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.chats.MenuItem
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.theme.rgb
import app.fondation.android.ui.thread.rows.symbolOf
import uniffi.fondation_client_core.compactTokensText
import uniffi.fondation_client_core.effortTitle
import uniffi.fondation_client_core.isModeAbove
import uniffi.fondation_client_core.permissionMode
import uniffi.fondation_client_core.permissionModes
import uniffi.fondation_client_core.permissionSimpleModeNote
import uniffi.fondation_client_core.phoneEffortFor
import uniffi.fondation_client_core.phoneModelLabel

/** What the "+" of the composer can add, in the order of its menu. */
data class PlusActions(
    val room: Int, val canPaste: () -> Boolean, val onCamera: () -> Unit, val onPhotos: () -> Unit, val onFiles: () -> Unit, val onPaste: () -> Unit, val onConnectors: (() -> Unit)? = null, val onSkills: (() -> Unit)? = null,
    /** Where a new chat starts: its computer, its branch. */
    val place: List<MenuItem> = emptyList(),
)

/** The history that a summary would shorten before the next message. */
data class CompactionOffer(val tokens: Long, val on: Boolean, val enabled: Boolean, val set: (Boolean) -> Unit)

data class PermissionChoice(val mode: String, val ceiling: String?, val advanced: Boolean, val set: (String) -> Unit)

/** "+" on a phone, a paper clip on a tablet, and the menu behind it. */
@Composable
fun PlusButton(actions: PlusActions, tablet: Boolean, permission: PermissionChoice?, compaction: CompactionOffer?) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    var open by remember { mutableStateOf(false) }
    var modes by remember { mutableStateOf(false) }
    val label = stringResource(R.string.add_attachment)
    val close = { open = false; modes = false }
    Box {
        Box(Modifier.testTag("fd.composer.plus").size(if (tablet) 40.dp else 44.dp).pressable({ haptics.play(HapticLevel.Tap); open = true }).semantics { contentDescription = label }, Alignment.Center) {
            if (tablet) Symbol(Sym.Attach, 16, tint = c.panel.fgMuted) else Symbol(Sym.Add, 19, tint = c.fg)
        }
        DropdownMenu(open, close, containerColor = c.popover) {
            if (modes && permission != null) { PermissionItems(permission, close); return@DropdownMenu }
            val room = actions.room > 0
            val entry: @Composable (String, Sym, Boolean, () -> Unit) -> Unit = { text, symbol, enabled, run ->
                DropdownMenuItem({ Text(text, style = Type.dynamic(16), color = c.fg) }, { close(); run() }, Modifier.alpha(if (enabled) 1f else 0.4f), enabled = enabled, leadingIcon = { Symbol(symbol, 17, tint = c.fg) })
            }
            entry(stringResource(R.string.camera), Sym.Camera, room, actions.onCamera)
            entry(stringResource(R.string.photos), Sym.PhotoStack, room, actions.onPhotos)
            entry(stringResource(R.string.files), Sym.File, room, actions.onFiles)
            if (remember(open) { actions.canPaste() }) entry(stringResource(R.string.paste), Sym.Paste, room, actions.onPaste)
            if (actions.onConnectors != null || actions.onSkills != null) HorizontalDivider(color = c.border)
            actions.onConnectors?.let { entry(stringResource(R.string.connectors), Sym.Link, true, it) }
            actions.onSkills?.let { entry(stringResource(R.string.skills), Sym.Wand, true, it) }
            if (actions.place.isNotEmpty()) HorizontalDivider(color = c.border)
            actions.place.forEach { item ->
                DropdownMenuItem(
                    { Column { Text(item.label, style = Type.dynamic(16), color = c.fg); item.detail?.let { Text(it, style = Type.dynamic(13), color = c.muted) } } }, { close(); item.run() },
                    leadingIcon = { Symbol(item.symbol ?: Sym.Folder, 17, tint = c.fg) }, trailingIcon = { Symbol(Sym.Forward, 13, tint = c.muted) },
                )
            }
            if (permission != null) {
                HorizontalDivider(color = c.border)
                val mode = permissionMode(permission.mode)
                DropdownMenuItem(
                    { Text(stringResource(R.string.permissions), style = Type.dynamic(16), color = c.fg); }, { modes = true },
                    Modifier.testTag("fd.composer.mode").semantics { contentDescription = mode.accessibilityLabel }, leadingIcon = { Symbol(symbolOf(mode.symbol, Sym.Shield), 17, tint = c.fg) },
                    trailingIcon = { Row(verticalAlignment = Alignment.CenterVertically) { Text(mode.title, style = Type.dynamic(14), color = c.muted); Symbol(Sym.Forward, 13, tint = c.muted) } },
                )
            }
            if (compaction != null) {
                HorizontalDivider(color = c.border)
                DropdownMenuItem(
                    { androidx.compose.foundation.layout.Column { Text(stringResource(R.string.compact_first), style = Type.dynamic(16), color = c.fg); Text(stringResource(R.string.tokens_before_send, compactTokensText(compaction.tokens.toULong())), style = Type.dynamic(13), color = c.muted) } },
                    { compaction.set(!compaction.on) }, Modifier.testTag("fd.composer.compact").semantics { selected = compaction.on }, enabled = compaction.enabled,
                    leadingIcon = { Box(Modifier.size(20.dp), Alignment.Center) { if (compaction.on) Symbol(Sym.Check, 16, tint = c.fg) } },
                )
            }
        }
    }
}

/** The four modes; in the simple interface, the one in effect and where to change it. */
@Composable
private fun PermissionItems(choice: PermissionChoice, close: () -> Unit) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    val now = permissionMode(choice.mode)
    val width = Modifier.widthIn(max = 280.dp).padding(horizontal = 12.dp, vertical = 8.dp)
    if (!choice.advanced) {
        Text(now.title, width, style = Type.dynamic(16, FontWeight.Medium), color = c.fg)
        Text(now.detail, width, style = Type.dynamic(13), color = c.muted)
        Text(permissionSimpleModeNote(), width, style = Type.dynamic(13), color = c.muted)
        return
    }
    permissionModes().forEach { m ->
        val allowed = !isModeAbove(m.mode, choice.ceiling)
        val ink = if (m.isWarning) c.warning else c.fg
        DropdownMenuItem(
            { Text(m.title, style = Type.dynamic(16), color = ink) }, { close(); if (m.mode != now.mode) { haptics.play(HapticLevel.Select); choice.set(m.mode) } }, Modifier.alpha(if (allowed) 1f else 0.4f).semantics { selected = m.mode == now.mode },
            enabled = allowed, leadingIcon = { Symbol(symbolOf(m.symbol, Sym.Shield), 17, tint = ink) }, trailingIcon = { if (m.mode == now.mode) Symbol(Sym.Check, 16, tint = c.fg) },
        )
    }
    HorizontalDivider(color = c.border)
    Text(now.detail, width, style = Type.dynamic(13), color = c.muted)
}

/** Full access stays in sight: a shield on a phone, a quiet line on a tablet. */
@Composable
fun RiskNote(choice: PermissionChoice, line: Boolean) {
    val mode = permissionMode(choice.mode)
    if (!mode.isWarning) return
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    val hint = stringResource(R.string.shows_permission_choices)
    Box {
        Row(
            Modifier.testTag("fd.composer.risk").then(if (line) Modifier.heightIn(min = 36.dp).padding(horizontal = 12.dp) else Modifier.size(28.dp, 44.dp)).pressable({ open = true }, label = hint).semantics(mergeDescendants = true) { contentDescription = mode.accessibilityLabel },
            Arrangement.spacedBy(6.dp, if (line) Alignment.Start else Alignment.CenterHorizontally), Alignment.CenterVertically,
        ) {
            Symbol(symbolOf(mode.symbol, Sym.Shield), if (line) 12 else 13, tint = c.warning)
            if (line) Text(mode.chipTitle, style = Type.scaled(13, FontWeight.Medium), color = c.warning, maxLines = 1)
        }
        DropdownMenu(open, { open = false }, containerColor = c.popover) { PermissionItems(choice) { open = false } }
    }
}

/** The model of the next message. A tap opens "Thread settings". */
@Composable
fun ModelChip(plan: ModelPlan, prefs: ModelPrefs, marks: Map<String, AccountMark>, tablet: Boolean, onOpen: () -> Unit) {
    val c = Fondation.colors
    val haptics = rememberHaptics()
    val option = plan.option
    val effort = option?.let { phoneEffortFor(prefs.effort, it) } ?: prefs.effort
    val label = prefs.chipLabel.ifEmpty { if (tablet) "full" else "compact" }
    val icon = prefs.advanced && label == "icon"
    val fast = if (option?.supportsFast == true && prefs.fast) stringResource(R.string.fast) else null
    val detail = listOfNotNull(effortTitle(effort), fast).joinToString(" · ").takeIf { prefs.advanced && label == "full" }
    val name = option?.shortLabel ?: phoneModelLabel(plan.shown?.substringAfterLast('|') ?: "claude")
    val provider = option?.provider ?: "Claude"
    val mark = option?.instanceId?.let(marks::get)
    val account = option?.group?.takeIf { mark?.accent != null }
    val spoken = listOfNotNull(stringResource(R.string.model_settings), option?.label ?: name, account, effortTitle(effort), fast).joinToString(", ")
    Row(
        Modifier.testTag("fd.composer.model").heightIn(min = 44.dp).pressable({ haptics.play(HapticLevel.Select); onOpen() }).semantics(mergeDescendants = true) { contentDescription = spoken }.padding(horizontal = 8.dp),
        Arrangement.spacedBy(5.dp), Alignment.CenterVertically,
    ) {
        if (icon) Box {
            AccountLogo(provider, mark, 20)
            EffortDot(effort, if (tablet) 6 else 7, Modifier.align(Alignment.TopEnd).offset(2.dp, (-2).dp))
        } else {
            if (tablet) AccountLogo(provider, mark, 14)
            Text(name, Modifier.weight(1f, fill = false).widthIn(max = 160.dp), style = Type.scaled(14, FontWeight.Medium), color = if (tablet) c.panel.controlFg else c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            detail?.let { Text(it, style = Type.scaled(12), color = c.muted, maxLines = 1) }
        }
        Symbol(Sym.ExpandDown, 9, tint = c.muted)
    }
}

/** How hard the model thinks, as a dot over its logo. */
@Composable
private fun EffortDot(effort: String, size: Int, modifier: Modifier) {
    val alpha = when (effort) { "low" -> 0.3f; "medium" -> 0.5f; "high" -> 0.7f; "xhigh" -> 0.85f; else -> 1f }
    Box(modifier.size((size + 3).dp).border(1.5.dp, Fondation.colors.screen, CircleShape).padding(1.5.dp).background(rgb(0x346BF1).copy(alpha = alpha), CircleShape))
}
