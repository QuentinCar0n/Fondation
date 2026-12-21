package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.TextButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import kotlinx.coroutines.flow.filter
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.fondation.android.data.UiError
import app.fondation.android.data.userText

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ThreadScreen(viewModel: ThreadViewModel, onBack: () -> Unit, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val listState = rememberLazyListState()
    // Follow the end of the list until the user scrolls away from it. Decided when a scroll settles,
    // not when content grows (growth alone makes canScrollForward true).
    var following by remember { mutableStateOf(true) }
    LaunchedEffect(listState) {
        snapshotFlow { listState.isScrollInProgress }.filter { !it }.collect { following = !listState.canScrollForward }
    }
    val tail = state.items.lastOrNull()
    LaunchedEffect(state.items.size, tail?.text?.length) {
        if (following && state.items.isNotEmpty()) {
            // A huge offset is clamped: this lands on the very end of the last item, even a tall one.
            listState.scrollToItem(state.items.size - 1, scrollOffset = Int.MAX_VALUE)
        }
    }
    Scaffold(
        modifier.fillMaxSize(),
        topBar = {
            TopAppBar(
                title = { Text(state.title.ifBlank { "Thread" }, maxLines = 1) },
                navigationIcon = {
                    TextButton(onClick = onBack) { Text("Back") }
                },
            )
        },
    ) { padding ->
        // The Scaffold padding already holds the system bars; consumed so imePadding adds only
        // what the keyboard covers beyond them.
        Column(Modifier.padding(padding).consumeWindowInsets(padding).imePadding()) {
            LazyColumn(
                Modifier.weight(1f).padding(horizontal = 16.dp),
                state = listState,
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                items(state.items, key = { it.id }) { item ->
                    val id = item.requestId()
                    TimelineRow(item, id != null && id in state.answering, viewModel::approve, viewModel::answer)
                }
            }
            state.error?.let {
                Text(errorText(it), Modifier.padding(horizontal = 16.dp), color = MaterialTheme.colorScheme.error)
            }
            Composer(state.draft, state.sending, state.running, viewModel::onDraft, viewModel::send, viewModel::stop)
        }
    }
}

private fun errorText(e: UiError): String = when (e) {
    UiError.Busy -> BUSY_MESSAGE
    UiError.Network -> "Could not reach your computer. Try again."
    UiError.Unauthorized, UiError.Revoked -> "This device is no longer allowed. Pair it again."
    UiError.ThreadClosed -> "This thread is closed."
    is UiError.Server -> "The server answered an error (${e.code}). ${e.detail}"
    is UiError.Other -> e.userText()
    else -> "Something went wrong. Try again."
}
