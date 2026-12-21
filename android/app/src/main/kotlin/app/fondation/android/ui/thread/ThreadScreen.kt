package app.fondation.android.ui.thread

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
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

@Composable
fun ThreadScreen(viewModel: ThreadViewModel, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val listState = rememberLazyListState()
    // Stick to the bottom while the user is at the bottom; stop following once they scroll up.
    val atBottom by remember {
        androidx.compose.runtime.derivedStateOf {
            val info = listState.layoutInfo
            val last = info.visibleItemsInfo.lastOrNull()
            last == null || last.index >= info.totalItemsCount - 1
        }
    }
    val tail = state.items.lastOrNull()
    LaunchedEffect(state.items.size, tail?.text?.length) {
        if (atBottom && state.items.isNotEmpty()) listState.scrollToItem(state.items.size - 1)
    }
    Column(modifier.fillMaxSize().imePadding()) {
        LazyColumn(
            Modifier.weight(1f).padding(horizontal = 16.dp),
            state = listState,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            items(state.items, key = { it.id }) { item ->
                TimelineRow(item, viewModel::approve, viewModel::answer)
            }
        }
        state.error?.let {
            Text(errorText(it), Modifier.padding(horizontal = 16.dp), color = MaterialTheme.colorScheme.error)
        }
        Composer(state.draft, state.sending, state.running, viewModel::onDraft, viewModel::send, viewModel::stop)
    }
}

private fun errorText(e: UiError): String = when (e) {
    UiError.Busy -> BUSY_MESSAGE
    UiError.Network -> "Impossible de joindre ton ordinateur. Réessaie."
    UiError.Unauthorized, UiError.Revoked -> "Cet appareil n'est plus autorisé. Appaire-le à nouveau."
    UiError.ThreadClosed -> "Ce fil est fermé."
    is UiError.Server -> "Le serveur a répondu une erreur (${e.code}). ${e.detail}"
    is UiError.Other -> e.detail
    else -> "Une erreur est survenue. Réessaie."
}
