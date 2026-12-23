package app.fondation.android.ui.approvals

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.rememberCopy
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.HapticLevel
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.rememberHaptics
import app.fondation.android.ui.thread.TimelineActions

internal const val MCP_MUTED = "fondation.mcp.signin.muted"
internal const val MCP_DONE = "fondation.mcp.signin.done"

/** "notion needs a sign-in", with what is left to do at its right. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun McpSignInRow(server: String, summary: String?, actions: TimelineActions) {
    val muted = rememberSetting { text(MCP_MUTED) }
    val done = rememberSetting { text(MCP_DONE) }
    val state = actions.requests.mcp.state(server)
    LaunchedEffect(server, actions.canAct) { if (actions.canAct && actions.requests.mcp.state(server) == null) actions.requests.mcp.check(server) }
    val signedIn = state?.signedIn == true || server in namesOf(done)
    val off = state?.turnedOff == true
    val opens = !signedIn && !off
    if (opens && server in namesOf(muted)) return
    val haptics = rememberHaptics()
    val copy = rememberCopy()
    val label = summary?.ifEmpty { null } ?: stringResource(R.string.mcp_needs_sign_in, server)
    val spoken = when {
        opens -> stringResource(R.string.mcp_sign_in_to, server)
        signedIn -> stringResource(R.string.mcp_row_signed_in, label)
        else -> stringResource(R.string.mcp_row_turned_off, label)
    }
    val open = { if (opens) { haptics.play(HapticLevel.Select); actions.open(Route.McpSignIn(actions.threadId, server)) } }
    val copyLine = { haptics.play(HapticLevel.Tap); copy(label) }
    val openHint = stringResource(R.string.mcp_open_hint)
    val copyHint = stringResource(R.string.copy)
    Row(
        Modifier.testTag("fd.mcp.row").fillMaxWidth().heightIn(min = 44.dp)
            .combinedClickable(remember { MutableInteractionSource() }, null, onLongClick = copyLine, onClick = open)
            .clearAndSetSemantics {
                contentDescription = spoken
                if (opens) { role = androidx.compose.ui.semantics.Role.Button; onClick(openHint) { open(); true } }
                onLongClick(copyHint) { copyLine(); true }
            }.padding(vertical = 4.dp),
        Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.width(18.dp), Alignment.Center) { Symbol(Sym.Server, 13, tint = RequestColors.tertiaryFg) }
        Text(label, Modifier.weight(1f), style = Type.dynamic(14), color = RequestColors.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(
            stringResource(if (signedIn) R.string.mcp_signed_in else if (off) R.string.mcp_turned_off else R.string.title_sign_in), Modifier.padding(end = 4.dp), style = Type.dynamic(14, FontWeight.Medium),
            color = if (signedIn) Fondation.colors.emerald else if (off) RequestColors.secondaryFg else RequestColors.primaryText,
        )
    }
}
