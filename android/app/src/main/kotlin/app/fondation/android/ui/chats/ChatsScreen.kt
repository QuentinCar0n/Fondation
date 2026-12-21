package app.fondation.android.ui.chats

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatsScreen(viewModel: ChatsViewModel, onOpenThread: (String) -> Unit, modifier: Modifier = Modifier) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    PullToRefreshBox(isRefreshing = state.refreshing, onRefresh = viewModel::refresh, modifier = modifier.fillMaxSize().safeDrawingPadding()) {
        if (state.groups.isEmpty()) {
            Text("No conversations yet.", Modifier.padding(16.dp))
        }
        LazyColumn(Modifier.fillMaxSize()) {
            state.groups.forEach { group ->
                item(key = "p:${group.project.id}") {
                    Text(
                        group.project.name,
                        style = MaterialTheme.typography.titleSmall,
                        modifier = Modifier.padding(start = 16.dp, top = 16.dp, end = 16.dp, bottom = 4.dp),
                    )
                }
                items(group.threads, key = { it.id }) { t ->
                    Row(Modifier.fillMaxWidth().clickable { onOpenThread(t.id) }.padding(horizontal = 16.dp, vertical = 12.dp)) {
                        Column(Modifier.weight(1f)) { Text(t.title.ifBlank { "Untitled" }) }
                        when (badgeFor(t.status)) {
                            ThreadBadge.RUNNING -> Text("Running", color = MaterialTheme.colorScheme.primary)
                            ThreadBadge.WAITING -> Text("Waiting", color = MaterialTheme.colorScheme.tertiary)
                            ThreadBadge.NONE -> {}
                        }
                    }
                }
            }
        }
    }
}
