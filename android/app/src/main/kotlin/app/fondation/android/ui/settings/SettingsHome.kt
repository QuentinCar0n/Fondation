package app.fondation.android.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.ui.components.ListRow
import app.fondation.android.ui.components.RowGroup
import app.fondation.android.ui.registry.LocalAreas
import app.fondation.android.ui.registry.ScreenScope
import app.fondation.android.ui.registry.SettingsPageSpec
import app.fondation.android.ui.shell.LocalPageSearch
import app.fondation.android.ui.shell.LocalSelectedDetail
import app.fondation.android.ui.shell.LocalTablet
import app.fondation.android.ui.shell.Route
import app.fondation.android.ui.theme.Dimens
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.Type

/** Rows of the registered pages. The settings area adds the account header and the ranked search. */
@Composable
fun ScreenScope.SettingsHome() {
    val areas = LocalAreas.current
    val search = LocalPageSearch.current
    val query = search.query.trim()
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(search.padding).padding(horizontal = 16.dp, vertical = 6.dp),
        Arrangement.spacedBy(Dimens.groupGap),
    ) {
        if (LocalTablet.current) Spacer(Modifier.height(44.dp))
        if (query.isEmpty()) {
            areas.settingsGroups().forEach { (group, pages) ->
                RowGroup(title = stringResource(group.title), rows = pages.map { page -> { PageRow(page) } })
            }
        } else {
            val found = areas.settingsPages().filter { stringResource(it.row).contains(query, true) || stringResource(it.title).contains(query, true) || it.id.contains(query, true) }
            if (found.isEmpty()) Text(stringResource(R.string.no_results), style = Type.scaled(16), color = Fondation.colors.muted)
            else RowGroup(rows = found.map { page -> { PageRow(page) } })
        }
    }
}

@Composable
private fun ScreenScope.PageRow(page: SettingsPageSpec) = ListRow(
    stringResource(page.row), symbol = page.symbol, chevron = true, selected = LocalSelectedDetail.current == Route.SettingsPage(page.id),
    onClick = { navigator.openDetail(Route.SettingsPage(page.id)) },
)
