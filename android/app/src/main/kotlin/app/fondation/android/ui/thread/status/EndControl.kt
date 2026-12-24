package app.fondation.android.ui.thread.status

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.glass
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import app.fondation.android.ui.theme.tabular
import app.fondation.android.ui.thread.feed.FeedState
import app.fondation.android.ui.thread.feed.ThreadFeed
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Back to the end of the thread: a round button while nothing new came, "3 new messages" once
 * messages land under the reader. The count starts when the reader leaves the end.
 */
@Composable
fun EndControl(far: Boolean, feed: ThreadFeed, state: FeedState, modifier: Modifier = Modifier, onClick: () -> Unit) {
    val reduced = LocalMotion.current.reduced
    AnimatedVisibility(
        far, modifier,
        enter = fadeIn(tween(180)) + if (reduced) fadeIn() else scaleIn(tween(180), 0.8f),
        exit = fadeOut(tween(180)) + if (reduced) fadeOut() else scaleOut(tween(180), 0.8f),
    ) {
        var last by remember { mutableStateOf<ULong?>(null) }
        var count by remember { mutableIntStateOf(0) }
        LaunchedEffect(state.items, state.ready) {
            if (!state.ready) return@LaunchedEffect
            val from = last ?: withContext(Dispatchers.Default) { feed.lastMessageOrdinal() }
            val new = withContext(Dispatchers.Default) { feed.newMessages(from) }
            // Said aloud, for a device test: its effects go on on the thread that answers.
            withContext(Dispatchers.Main.immediate) { last = from; count = new }
        }
        AnimatedContent(count > 0, transitionSpec = { fadeIn(tween(180)) togetherWith fadeOut(tween(120)) }, contentAlignment = Alignment.CenterEnd, label = "end") { some ->
            if (some) NewMessagesPill(count, onClick) else ScrollToEndButton(onClick)
        }
    }
}

@Composable
private fun NewMessagesPill(count: Int, onClick: () -> Unit) {
    val c = Fondation.colors
    val text = pluralStringResource(R.plurals.new_messages, count, count)
    val spoken = stringResource(R.string.new_messages_spoken, text)
    Box(Modifier.testTag("fd.thread.newMessages").heightIn(min = 44.dp).pressable(onClick).semantics { contentDescription = spoken }, Alignment.Center) {
        Row(Modifier.glass(CircleShape).heightIn(min = 28.dp).padding(horizontal = 12.dp).clearAndSetSemantics {}, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Symbol(Sym.ArrowDown, 13, tint = c.fg)
            Text(text, style = Type.scaled(13, FontWeight.SemiBold).tabular(), color = c.fg, maxLines = 1)
        }
    }
}

@Composable
private fun ScrollToEndButton(onClick: () -> Unit) {
    val label = stringResource(R.string.scroll_to_end)
    Box(Modifier.testTag("fd.thread.scrollToEnd").size(44.dp).pressable(onClick).semantics { contentDescription = label }, Alignment.Center) {
        Box(Modifier.size(32.dp).glass(CircleShape), Alignment.Center) { Symbol(Sym.ExpandDown, 13, tint = Fondation.colors.fg) }
    }
}
