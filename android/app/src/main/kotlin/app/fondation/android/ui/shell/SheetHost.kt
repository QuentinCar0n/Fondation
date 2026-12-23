package app.fondation.android.ui.shell

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.fondation.android.ui.components.FondationSheet
import app.fondation.android.ui.components.FullScreenCover
import app.fondation.android.ui.components.SheetSize

/** The sheets and covers of the state, each in its window, the last one in front. */
@Composable
fun SheetHost(shell: ShellModel, sheets: List<List<Route>>) {
    sheets.forEachIndexed { index, stack ->
        val first = stack.first()
        key(index, first) {
            val navigator = remember(shell) { SheetNavigator(shell) }
            val body: @Composable () -> Unit = {
                // The window of a sheet has its own back button: pages of the sheet leave first.
                BackHandler { shell.backInSheet() }
                StackHost(first, stack.drop(1), navigator, shell::backInSheet, Modifier.fillMaxSize())
            }
            when (first.presentation) {
                Presentation.Cover -> FullScreenCover(shell::backInSheet, body)
                Presentation.MediumSheet -> FondationSheet(shell::closeSheet, size = SheetSize.Medium) { Box(Modifier.fillMaxHeight()) { body() } }
                Presentation.Sheet, Presentation.Push -> FondationSheet(shell::closeSheet) { Box(Modifier.fillMaxHeight()) { body() } }
            }
        }
    }
}
